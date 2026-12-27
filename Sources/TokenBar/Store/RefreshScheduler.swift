import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class RefreshScheduler {
    unowned let store: AppStore
    var backoff = RefreshBackoff()
    var now: () -> Date = Date.init
    private var pendingRefresh = false
    private var pendingBypass = false
    private var pendingHistoryOnly = true
    private var pendingScheduled = true
    private var visibilityToken: UInt64?
    private var nextVisibilityToken: UInt64 = 0
    private var refreshStarting: Bool { visibilityToken != nil }
    private var clock: Timer?
    private var poll: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var running = false
    private var idleReasons: Set<Notification.Name> = []
    var pausedForSleep: Bool { !idleReasons.isEmpty }
    var onIdleChange: ((_ paused: Bool) -> Void)?
    private(set) var panelVisible = false
    private(set) var windowVisible = false
    private var lastPolled: [String: Date] = [:]
    var activeTimerCount: Int { [clock, poll].compactMap { $0 }.filter(\.isValid).count }

    func start() {
        stop()
        running = true
        let generation = store.profileGeneration
        startClock(generation: generation)
        schedulePoll()
        let center = NSWorkspace.shared.notificationCenter
        // A screen wake does not mean this user's session has resumed.
        let transitions = [
            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        ]
        for (sleep, wake) in transitions {
            let pause = center.addObserver(forName: sleep, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                    self.pauseForIdle(reason: sleep)
                }
            }
            let resume = center.addObserver(forName: wake, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                    await self.resumeFromIdle(reason: sleep)
                }
            }
            workspaceObservers.append(contentsOf: [pause, resume])
        }
    }

    private func startClock(generation: Int) {
        clock?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self, self.clock === timer, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                self.store.now = Date()
            }
        }
        timer.tolerance = 2.0
        clock = timer
    }

    func pauseForIdle(reason: Notification.Name = NSWorkspace.willSleepNotification) {
        guard running, idleReasons.insert(reason).inserted, idleReasons.count == 1 else { return }
        poll?.invalidate(); poll = nil
        clock?.invalidate(); clock = nil
        visibilityToken = nil
        onIdleChange?(true)
    }

    func resumeFromIdle(reason: Notification.Name = NSWorkspace.willSleepNotification) async {
        guard running, idleReasons.remove(reason) != nil, idleReasons.isEmpty else { return }
        startClock(generation: store.profileGeneration)
        onIdleChange?(false)
        await refresh(bypassBackoff: false)
    }

    func stop() {
        running = false
        idleReasons.removeAll()
        pendingRefresh = false; pendingBypass = false; pendingHistoryOnly = true; pendingScheduled = true
        visibilityToken = nil
        backoff = RefreshBackoff()
        lastPolled = [:]
        poll?.invalidate(); poll = nil; clock?.invalidate(); clock = nil
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    init(store: AppStore) { self.store = store }

    func refresh(historyOnly: Bool = false, bypassBackoff: Bool = true, scheduled: Bool = false) async {
        let store = self.store
        if let restore = store.initialRestoreTask {
            let generation = store.profileGeneration
            await restore.value
            guard store.profileGeneration == generation else { return }
            store.initialRestoreTask = nil
        }
        guard !store.isStopped, !pausedForSleep || bypassBackoff else { return }
        store.now = Date()
        guard !store.isDemo else { return }
        if store.isRefreshing {
            pendingRefresh = true
            pendingBypass = pendingBypass || bypassBackoff
            pendingHistoryOnly = pendingHistoryOnly && historyOnly
            pendingScheduled = pendingScheduled && scheduled
            return
        }
        poll?.invalidate(); poll = nil
        let generation = store.profileGeneration
        defer { if store.profileGeneration == generation { schedulePoll() } }
        var nextHistory = historyOnly, nextBypass = bypassBackoff, nextScheduled = scheduled
        repeat {
            pendingRefresh = false
            pendingBypass = false
            pendingHistoryOnly = true
            pendingScheduled = true
            await performRefresh(historyOnly: nextHistory, bypassBackoff: nextBypass, scheduled: nextScheduled && !nextBypass)
            guard store.profileGeneration == generation else { return }
            nextHistory = pendingHistoryOnly; nextBypass = pendingBypass; nextScheduled = pendingScheduled
        } while !store.isStopped && !store.isDemo && pendingRefresh && (!pausedForSleep || nextBypass)
    }
    func refreshSourceKey(_ account: AccountConfig) -> String {
        return account.id.uuidString + ":" + AccountEmail.sourceSignature(account)
    }
    func refreshSourceKey(_ source: SnapshotSource) -> String {
        "source:" + refreshSourceKey(source.connection)
    }
    func remainingBackoff(for account: AccountConfig, at date: Date) -> Int? {
        let accountKey = refreshSourceKey(account)
        guard backoff.shouldRefresh(accountKey, at: date, bypassBackoff: true) else { return nil }
        let source = store.snapshotSources.first { $0.id == account.snapshotSourceID }
        if let source, !backoff.shouldRefresh(refreshSourceKey(source), at: date, bypassBackoff: true) { return nil }
        let accountDelay = backoff.remaining(accountKey, at: date) ?? 0
        let sourceDelay = source.flatMap { backoff.remaining(refreshSourceKey($0), at: date) } ?? 0
        return max(accountDelay, sourceDelay) > 0 ? max(accountDelay, sourceDelay) : nil
    }

    func performRefresh(historyOnly: Bool, bypassBackoff: Bool, scheduled: Bool = false) async {
        let store = self.store
        guard !store.isStopped, !store.isDemo else { return }
        let requestedRange = store.trendRange
        let generation = store.profileGeneration
        defer { if store.profileGeneration == generation { store.isRefreshing = false } }
        store.menuBarPresenter.rememberMenuReadings()
        store.accountRegistry.rememberAccountEmails()
        store.menuBarPresenter.rememberMenuChoices()
        store.isRefreshing = true
        let currentRevision = store.revision
        await store.beforeRefresh?()
        guard store.revision == currentRevision else { return }
        var authorizations = store.quotaSourceAuthorizationRevisions
        func sourceReadIsAuthorized(_ id: UUID) -> Bool {
            !store.blockedQuotaSourceIDs.contains(id) &&
                authorizations[id, default: 0] == store.quotaSourceAuthorizationRevisions[id, default: 0]
        }
        let provider = store.client
        let startedAt = now()
        var checkedConnection = false
        var skippedSources: Set<UUID> = []
        var catalogs: [UUID: SnapshotCatalog] = [:]
        var sourceErrors: [UUID: ProviderError] = [:]
        await withTaskGroup(of: (UUID, String, Result<SnapshotCatalog, ProviderError>).self) { group in
            for source in store.snapshotSources {
                let sourceKey = refreshSourceKey(source)
                let known = store.accounts.filter { $0.snapshotSourceID == source.id }
                let collectible = known.filter { $0.enabled && backoff.shouldRefresh(refreshSourceKey($0), at: startedAt, bypassBackoff: bypassBackoff) }
                guard source.discoversAccounts || !collectible.isEmpty else { skippedSources.insert(source.id); continue }
                if scheduled && !pollIsDue(source.connection, key: sourceKey, at: startedAt) {
                    skippedSources.insert(source.id); continue
                }
                if !backoff.shouldRefresh(sourceKey, at: startedAt, bypassBackoff: bypassBackoff) {
                    skippedSources.insert(source.id); continue
                }
                lastPolled[sourceKey] = startedAt
                checkedConnection = true
                let collectionStarted = ProcessInfo.processInfo.systemUptime
                let isGod = store.cloudQuotaSources[source.id] != nil
                if let error = await store.beforeSourceRefresh?(source.id) {
                    Diagnostics.shared.recordCollection(account: source.connection, startedAt: collectionStarted, status: error.readingStatus, error: error, isGod: isGod)
                    guard store.revision == currentRevision, store.profileGeneration == generation else { group.cancelAll(); break }
                    sourceErrors[source.id] = error
                    backoff.record(sourceKey, status: error.readingStatus, error: error, at: Date())
                    continue
                }
                guard store.revision == currentRevision, !store.isStopped else { skippedSources.insert(source.id); continue }
                if store.blockedQuotaSourceIDs.contains(source.id) { skippedSources.insert(source.id); continue }
                authorizations[source.id] = store.quotaSourceAuthorizationRevisions[source.id, default: 0]
                if let cloud = store.cloudQuotaSources[source.id] {
                    do {
                        catalogs[source.id] = try cloud.fetchCatalog()
                        Diagnostics.shared.recordCollection(account: source.connection, startedAt: collectionStarted, status: .connected, isGod: true)
                        backoff.reset(sourceKey)
                    } catch {
                        let error = error as? ProviderError ?? .unavailable
                        Diagnostics.shared.recordCollection(account: source.connection, startedAt: collectionStarted, status: error.readingStatus, error: error, isGod: true)
                        sourceErrors[source.id] = error
                        backoff.record(sourceKey, status: error.readingStatus, error: error, at: Date())
                    }
                    continue
                }
                group.addTask {
                    do {
                        let catalog = try await provider.fetchCatalog(source.connection, range: !collectible.isEmpty ? requestedRange : .hour)
                        Diagnostics.shared.recordCollection(account: source.connection, startedAt: collectionStarted, status: .connected)
                        return (source.id, sourceKey, .success(catalog))
                    } catch {
                        let error = error as? ProviderError ?? .unavailable
                        Diagnostics.shared.recordCollection(account: source.connection, startedAt: collectionStarted, status: error.readingStatus, error: error)
                        return (source.id, sourceKey, .failure(error))
                    }
                }
            }
            for await (id, sourceKey, result) in group {
                guard store.revision == currentRevision, store.profileGeneration == generation else { group.cancelAll(); continue }
                switch result {
                case .success(let catalog):
                    catalogs[id] = catalog
                    backoff.reset(sourceKey)
                case .failure(let error):
                    sourceErrors[id] = error
                    backoff.record(sourceKey, status: error.readingStatus, error: error, at: Date())
                }
            }
        }
        guard store.revision == currentRevision else { return }
        // Revocation can happen while a source read is suspended. A later
        // grant does not authorize an earlier response from the old grant.
        for source in store.snapshotSources where !sourceReadIsAuthorized(source.id) {
            catalogs.removeValue(forKey: source.id)
        }
        store.accountRegistry.reconcileSnapshotAccounts(catalogs)
        let catalogEntriesBySource = catalogs.mapValues { RefreshResultLookup($0.entries, key: \.id) }
        let configs = store.accounts.filter { account in
            guard account.enabled, !historyOnly || account.provider == .snapshot else { return false }
            if let source = account.snapshotSourceID, skippedSources.contains(source) { return false }
            if scheduled, account.snapshotSourceID == nil, !pollIsDue(account, key: refreshSourceKey(account), at: startedAt) { return false }
            let key = refreshSourceKey(account)
            if backoff.shouldRefresh(key, at: startedAt, bypassBackoff: bypassBackoff) { return true }
            // A local mirror can already have delivered a fresh, timestamped
            // reading. Leave remote source and provider retry policies intact.
            guard account.method == .snapshotFile, backoff.entries[key]?.waitingForLogin == true,
                  let source = account.snapshotSourceID, sourceReadIsAuthorized(source),
                  let previous = store.readings[account.id], previous.status == .needsAuth,
                  let next = catalogEntriesBySource[source]?[account.sourceAccountID]?.reading,
                  next.sourceCollectedAt != nil, next.hasVisibleQuota, next.isFresh(at: startedAt),
                  let observed = next.trustedObservation(at: startedAt) else { return false }
            return observed > max(previous.checkedAt, previous.sourceCollectedAt ?? .distantPast)
        }
        let configsByID = RefreshResultLookup(configs, key: \.id)
        await withTaskGroup(of: (UUID, AccountReading, ProviderError?).self) { group in
            for config in configs where config.snapshotSourceID == nil {
                lastPolled[refreshSourceKey(config)] = startedAt
                checkedConnection = true
                group.addTask {
                    let collectionStarted = ProcessInfo.processInfo.systemUptime
                    do {
                        let reading = try await provider.fetch(config, range: requestedRange)
                        Diagnostics.shared.recordCollection(account: config, startedAt: collectionStarted, status: reading.status)
                        return (config.id, reading, nil)
                    }
                    catch {
                        let error = error as? ProviderError ?? .unavailable
                        Diagnostics.shared.recordCollection(account: config, startedAt: collectionStarted, status: error.readingStatus, error: error)
                        return (config.id, AccountReading(status: error.readingStatus,
                            checkedAt: Date(), lastSuccessAt: nil, detail: error.message), error)
                    }
                }
            }
            var results: [UUID: AccountReading] = [:]
            var fetchErrors: [UUID: ProviderError] = [:]
            for await (id, reading, error) in group {
                guard store.revision == currentRevision, store.profileGeneration == generation else { group.cancelAll(); continue }
                results[id] = reading
                fetchErrors[id] = error
                if let config = configsByID[id] {
                    recordHealth(reading, account: config, error: error)
                }
            }
            guard store.revision == currentRevision, store.profileGeneration == generation else { return }
            for config in configs {
                guard let sourceID = config.snapshotSourceID else { continue }
                if let entry = catalogEntriesBySource[sourceID]?[config.sourceAccountID] {
                    results[config.id] = entry.reading
                } else {
                    let error = sourceErrors[sourceID] ?? .unavailable
                    fetchErrors[config.id] = error
                    results[config.id] = AccountReading(status: error.readingStatus,
                        checkedAt: Date(), lastSuccessAt: nil,
                        detail: catalogs[sourceID] == nil ? error.message : "来源暂未返回此账号，等待下次同步。")
                }
            }
            let accountPositions = RefreshResultLookup(store.accounts.enumerated(), key: { $0.element.id })
            let enabledIDs = Set(store.accounts.lazy.filter(\.enabled).map(\.id))
            let baseline = store.readings
            var orderChanged = false
            store.now = Date()
            let refreshedIDs = Set(configs.map(\.id))
            var identities = Set(store.accounts.filter { $0.enabled && !refreshedIDs.contains($0.id) }
                .compactMap { store.readingCache[$0.id]?.reading?.identityKey })
            for config in configs {
                let id = config.id
                guard store.revision == currentRevision, var reading = results[id], enabledIDs.contains(id) else { continue }
                // The second task group can suspend after catalog discovery;
                // preserve any quarantine applied while other accounts load.
                if let sourceID = config.snapshotSourceID, !sourceReadIsAuthorized(sourceID) { continue }
                if let sourceID = config.snapshotSourceID, fetchErrors[id] == nil || catalogs[sourceID] != nil {
                    // Missing rows are account failures; transport errors already delay the source.
                    recordHealth(reading, account: config, error: fetchErrors[id])
                }
                let retainsQuota: Bool
                switch fetchErrors[id] {
                case .unavailable?, .rateLimited?: retainsQuota = true
                default: retainsQuota = false
                }
                if reading.status == .unavailable, retainsQuota, var previous = baseline[id] {
                    previous.status = reading.status; previous.checkedAt = reading.checkedAt
                    previous.detail = reading.detail; previous.reason = reading.reason
                    reading = previous
                }
                reading = reading.retainingClientRefreshReading(baseline[id])
                if let identity = reading.identityKey, !identities.insert(identity).inserted {
                    reading = AccountReading(status: .notConfigured, checkedAt: Date(), lastSuccessAt: nil, detail: ProviderError.duplicate.message, reason: "duplicate")
                }
                store.storePersistence.recordResetHistory(account: config, previous: baseline[id], next: reading)
                store.setReading(reading, for: config)
                if config.provider == .snapshot, let order = reading.displayOrder,
                   let index = accountPositions[id]?.offset, store.accounts[index].displayOrder != order {
                    store.accounts[index].displayOrder = order
                    orderChanged = true
                }
            }
            if orderChanged {
                do { try store.storePersistence.save(store.accounts, name: "accounts.json") }
                catch { store.setIssue(.accountsWriteFailed, "账号排序暂未保存，下次刷新会重试。") }
            }
        }
        guard store.revision == currentRevision, store.profileGeneration == generation else { return }
        // An empty profile can complete its first explicit check. Skipped
        // retries and polls with nothing due must not advance the timestamp.
        let initialEmptyCheck = bypassBackoff && !historyOnly && store.lastRefresh == nil &&
            store.accounts.isEmpty && store.snapshotSources.isEmpty
        if checkedConnection || initialEmptyCheck { store.lastRefresh = Date() }
        store.menuBarPresenter.rememberMenuReadings()
        store.accountRegistry.rememberAccountEmails()
        store.menuBarPresenter.rememberMenuChoices()
        store.storePersistence.persistReadings()
        store.flushLocalHistory(ifDue: true)
        store.storePersistence.persistResetCalendarHistoryIfNeeded()
        guard store.revision == currentRevision, store.profileGeneration == generation else { return }
        store.now = Date()
        store.isRefreshing = false
        if store.revision == currentRevision { store.storeInsights.updateInsights() }
        if store.revision == currentRevision { store.publishWidgetSnapshot() }
    }
    private func recordHealth(_ reading: AccountReading, account: AccountConfig, error: ProviderError? = nil) {
        let date = Date()
        let retry = reading.retryAt.map { ProviderError.rateLimited(retryAfter: max(0, $0.timeIntervalSince(date))) }
            ?? (reading.reason == "rate_limited" ? .rateLimited(retryAfter: nil) : nil)
        backoff.record(refreshSourceKey(account), status: reading.status, error: error ?? retry, at: date)
    }

    func pollingInterval(for account: AccountConfig) -> TimeInterval {
        if !panelVisible && !windowVisible && (account.provider != .snapshot || account.method == .snapshotSSH) { return max(60, store.refreshSeconds) }
        return store.refreshSeconds
    }

    var pollInterval: TimeInterval {
        let connections = store.accounts.filter(\.enabled) + store.snapshotSources.filter(\.discoversAccounts).map(\.connection)
        return connections.map { pollingInterval(for: $0) }.min() ?? store.refreshSeconds
    }

    var diagnosticsPollingState: Diagnostics.PollingState {
        .init(interval: pollInterval, nextPollIn: poll?.fireDate.timeIntervalSinceNow,
              panelVisible: panelVisible, windowVisible: windowVisible,
              active: running && !pausedForSleep && !store.isStopped && !store.isDemo, sleeping: pausedForSleep)
    }

    private func pollIsDue(_ account: AccountConfig, key: String, at date: Date) -> Bool {
        rebaseFuturePoll(key, at: date, interval: pollingInterval(for: account))
        return lastPolled[key].map { date.timeIntervalSince($0) >= pollingInterval(for: account) } ?? true
    }

    private func rebaseFuturePoll(_ key: String, at date: Date, interval: TimeInterval) {
        if let last = lastPolled[key], last.timeIntervalSince(date) > 1 {
            lastPolled[key] = date.addingTimeInterval(-interval)
        }
    }

    func setVisibility(panel: Bool? = nil, window: Bool? = nil, refreshIfNeeded: Bool = true) {
        let wasVisible = panelVisible || windowVisible
        if let panel { panelVisible = panel }
        if let window { windowVisible = window }
        guard refreshIfNeeded, !wasVisible, panelVisible || windowVisible, !pausedForSleep, !store.isStopped, !store.isDemo,
              !store.isRefreshing, !refreshStarting else { schedulePoll(allowCatchUp: refreshIfNeeded); return }
        let now = now()
        guard store.accounts.contains(where: { account in
            guard account.enabled else { return false }
            if let observed = store.readingCache[account.id]?.reading?.observationTime,
               now.timeIntervalSince(observed) < store.refreshSeconds { return false }
            guard backoff.shouldRefresh(refreshSourceKey(account), at: now, bypassBackoff: false) else { return false }
            if let id = account.snapshotSourceID, let source = store.snapshotSources.first(where: { $0.id == id }) {
                return backoff.shouldRefresh(refreshSourceKey(source), at: now, bypassBackoff: false)
            }
            return true
        }) else { schedulePoll(); return }
        poll?.invalidate(); poll = nil
        nextVisibilityToken &+= 1
        let token = nextVisibilityToken
        visibilityToken = token
        let generation = store.profileGeneration
        Task { [weak self] in
            guard let self, self.visibilityToken == token else { return }
            self.visibilityToken = nil
            guard self.store.profileGeneration == generation, !self.pausedForSleep, !self.store.isStopped else {
                self.schedulePoll(); return
            }
            await self.refresh(bypassBackoff: false, scheduled: true)
        }
    }

    func schedulePoll(allowCatchUp: Bool = true) {
        poll?.invalidate(); poll = nil
        guard running, !pausedForSleep, !store.isStopped, !store.isDemo, !store.isRefreshing, !refreshStarting else { return }
        let generation = store.profileGeneration
        let now = now()
        let connections = store.accounts.filter { $0.enabled && $0.snapshotSourceID == nil }.map { ($0, refreshSourceKey($0)) } +
            store.snapshotSources.filter { source in
                source.discoversAccounts || store.accounts.contains { account in
                    account.enabled && account.snapshotSourceID == source.id &&
                        backoff.shouldRefresh(refreshSourceKey(account), at: now, bypassBackoff: false)
                }
            }.map { ($0.connection, refreshSourceKey($0)) }
        let delay = connections.map { account, key -> TimeInterval in
            guard backoff.shouldRefresh(key, at: now, bypassBackoff: false) else { return pollInterval }
            let interval = pollingInterval(for: account)
            rebaseFuturePoll(key, at: now, interval: interval)
            return lastPolled[key].map {
                let remaining = $0.addingTimeInterval(interval).timeIntervalSince(now)
                return remaining > 0.1 ? remaining : (allowCatchUp ? 0.1 : interval)
            } ?? pollInterval
        }.min() ?? pollInterval
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self, self.poll === timer, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                await self.refresh(bypassBackoff: false, scheduled: true)
            }
        }
        timer.tolerance = min(2.0, pollInterval * 0.15)
        poll = timer
    }

}

// Retain the first match if an unexpected duplicate key reaches result application.
struct RefreshResultLookup<Key: Hashable, Value> {
    private let valuesByKey: [Key: Value]

    init<Values: Sequence>(_ values: Values, key: (Value) -> Key) where Values.Element == Value {
        valuesByKey = Dictionary(values.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
    }

    subscript(key: Key) -> Value? { valuesByKey[key] }
}
