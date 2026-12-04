import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class RefreshScheduler {
    unowned let store: AppStore
    var backoff = RefreshBackoff()
    private var pendingRefresh = false
    private var pendingBypass = false
    private var pendingHistoryOnly = true
    private var clock: Timer?
    private var poll: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var running = false
    private var pausedForSleep = false
    var activeTimerCount: Int { [clock, poll].compactMap { $0 }.filter(\.isValid).count }

    func start() {
        stop()
        running = true
        pausedForSleep = false
        let generation = store.profileGeneration
        startClock(generation: generation)
        schedulePoll()
        let center = NSWorkspace.shared.notificationCenter
        let wakeNames: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]
        let sleepNames: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        for name in sleepNames {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                    self.pauseForIdle()
                }
            }
            workspaceObservers.append(token)
        }
        for name in wakeNames {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                    await self.resumeFromIdle()
                }
            }
            workspaceObservers.append(token)
        }
    }

    private func startClock(generation: Int) {
        clock?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                self.store.now = Date()
            }
        }
        timer.tolerance = 2.0
        clock = timer
    }

    private func pauseForIdle() {
        guard running, !pausedForSleep else { return }
        pausedForSleep = true
        poll?.invalidate(); poll = nil
        clock?.invalidate(); clock = nil
    }

    private func resumeFromIdle() async {
        guard running else { return }
        if pausedForSleep {
            pausedForSleep = false
            startClock(generation: store.profileGeneration)
            schedulePoll()
        }
        await refresh(bypassBackoff: false)
    }

    func stop() {
        running = false
        pausedForSleep = false
        pendingRefresh = false; pendingBypass = false; pendingHistoryOnly = true
        backoff = RefreshBackoff()
        poll?.invalidate(); poll = nil; clock?.invalidate(); clock = nil
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    init(store: AppStore) { self.store = store }

    func refresh(historyOnly: Bool = false, bypassBackoff: Bool = true) async {
        let store = self.store
        guard !store.isStopped else { return }
        store.now = Date()
        guard !store.isDemo else { return }
        if store.isRefreshing {
            pendingRefresh = true
            pendingBypass = pendingBypass || bypassBackoff
            pendingHistoryOnly = pendingHistoryOnly && historyOnly
            return
        }
        let generation = store.profileGeneration
        var nextHistory = historyOnly, nextBypass = bypassBackoff
        repeat {
            pendingRefresh = false
            pendingBypass = false
            pendingHistoryOnly = true
            await performRefresh(historyOnly: nextHistory, bypassBackoff: nextBypass)
            guard store.profileGeneration == generation else { return }
            nextHistory = pendingHistoryOnly; nextBypass = pendingBypass
        } while !store.isStopped && !store.isDemo && pendingRefresh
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

    func performRefresh(historyOnly: Bool, bypassBackoff: Bool) async {
        let store = self.store
        guard !store.isStopped, !store.isDemo else { return }
        let requestedRange = store.trendRange
        let generation = store.profileGeneration
        defer { if store.profileGeneration == generation { store.isRefreshing = false } }
        store.rememberMenuReadings()
        store.rememberAccountEmails()
        store.rememberMenuChoices()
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
        let startedAt = Date()
        var skippedSources: Set<UUID> = []
        var catalogs: [UUID: SnapshotCatalog] = [:]
        var sourceErrors: [UUID: ProviderError] = [:]
        await withTaskGroup(of: (UUID, String, Result<SnapshotCatalog, ProviderError>).self) { group in
            for source in store.snapshotSources {
                let sourceKey = refreshSourceKey(source)
                let known = store.accounts.filter { $0.snapshotSourceID == source.id }
                let collectible = known.filter { $0.enabled && backoff.shouldRefresh(refreshSourceKey($0), at: startedAt, bypassBackoff: bypassBackoff) }
                guard source.discoversAccounts || !collectible.isEmpty else { skippedSources.insert(source.id); continue }
                if !backoff.shouldRefresh(sourceKey, at: startedAt, bypassBackoff: bypassBackoff) {
                    skippedSources.insert(source.id); continue
                }
                if let error = await store.beforeSourceRefresh?(source.id) {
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
                        backoff.reset(sourceKey)
                    } catch {
                        let error = error as? ProviderError ?? .unavailable
                        sourceErrors[source.id] = error
                        backoff.record(sourceKey, status: error.readingStatus, error: error, at: Date())
                    }
                    continue
                }
                group.addTask {
                    do { return (source.id, sourceKey, .success(try await provider.fetchCatalog(source.connection, range: !collectible.isEmpty ? requestedRange : .hour))) }
                    catch { return (source.id, sourceKey, .failure(error as? ProviderError ?? .unavailable)) }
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
        store.reconcileSnapshotAccounts(catalogs)
        let configs = store.accounts.filter { account in
            guard account.enabled, !historyOnly || account.provider == .snapshot else { return false }
            if let source = account.snapshotSourceID, skippedSources.contains(source) { return false }
            return backoff.shouldRefresh(refreshSourceKey(account), at: startedAt, bypassBackoff: bypassBackoff)
        }
        await withTaskGroup(of: (UUID, AccountReading, ProviderError?).self) { group in
            for config in configs where config.snapshotSourceID == nil {
                group.addTask {
                    do { return (config.id, try await provider.fetch(config, range: requestedRange), nil) }
                    catch {
                        let error = error as? ProviderError ?? .unavailable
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
                if let config = configs.first(where: { $0.id == id }) {
                    recordHealth(reading, account: config, error: error)
                }
            }
            guard store.revision == currentRevision, store.profileGeneration == generation else { return }
            for config in configs {
                guard let sourceID = config.snapshotSourceID else { continue }
                if let entry = catalogs[sourceID]?.entries.first(where: { $0.id == config.sourceAccountID }) {
                    results[config.id] = entry.reading
                } else {
                    let error = sourceErrors[sourceID] ?? .unavailable
                    fetchErrors[config.id] = error
                    results[config.id] = AccountReading(status: error.readingStatus,
                        checkedAt: Date(), lastSuccessAt: nil,
                        detail: catalogs[sourceID] == nil ? error.message : "来源暂未返回此账号，等待下次同步。")
                }
            }
            let baseline = store.readings
            var orderChanged = false
            store.now = Date()
            let refreshedIDs = Set(configs.map(\.id))
            var identities = Set(store.accounts.filter { $0.enabled && !refreshedIDs.contains($0.id) }
                .compactMap { store.readingCache[$0.id]?.reading?.identityKey })
            for config in configs {
                let id = config.id
                guard store.revision == currentRevision, var reading = results[id], store.accounts.contains(where: { $0.id == id && $0.enabled }) else { continue }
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
                store.recordResetHistory(account: config, previous: baseline[id], next: reading)
                store.setReading(reading, for: config)
                if config.provider == .snapshot, let order = reading.displayOrder,
                   let index = store.accounts.firstIndex(where: { $0.id == id }), store.accounts[index].displayOrder != order {
                    store.accounts[index].displayOrder = order
                    orderChanged = true
                }
            }
            if orderChanged {
                do { try store.save(store.accounts, name: "accounts.json") }
                catch { store.setIssue(.accountsWriteFailed, "账号排序暂未保存，下次刷新会重试。") }
            }
        }
        if store.revision == currentRevision { store.lastRefresh = Date(); store.rememberMenuReadings(); store.rememberAccountEmails(); store.rememberMenuChoices(); store.persistReadings(); store.persistResetCalendarHistoryIfNeeded() }
        guard store.revision == currentRevision, store.profileGeneration == generation else { return }
        store.now = Date()
        store.isRefreshing = false
        if store.revision == currentRevision { store.updateInsights() }
        if store.revision == currentRevision { store.publishWidgetSnapshot() }
    }
    private func recordHealth(_ reading: AccountReading, account: AccountConfig, error: ProviderError? = nil) {
        let date = Date()
        let retry = reading.retryAt.map { ProviderError.rateLimited(retryAfter: max(0, $0.timeIntervalSince(date))) }
            ?? (reading.reason == "rate_limited" ? .rateLimited(retryAfter: nil) : nil)
        backoff.record(refreshSourceKey(account), status: reading.status, error: error ?? retry, at: date)
    }

    func schedulePoll() {
        poll?.invalidate(); poll = nil
        guard running, !pausedForSleep, !store.isStopped else { return }
        let generation = store.profileGeneration
        let timer = Timer.scheduledTimer(withTimeInterval: store.refreshSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.store.profileGeneration == generation, !self.store.isStopped else { return }
                await self.refresh(bypassBackoff: false)
            }
        }
        timer.tolerance = min(2.0, store.refreshSeconds * 0.15)
        poll = timer
    }

}
