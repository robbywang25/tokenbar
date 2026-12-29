import AppKit
import Combine
import Foundation

@MainActor
final class GodWorkspace: ObservableObject {
    let store: AppStore
    @Published private(set) var syncSwitches = true
    @Published private(set) var isSyncing = false
    @Published private(set) var syncMessage: String?
    @Published private(set) var quotaMessage: String?
    @Published private(set) var pendingRecordCount = 0
    @Published private(set) var lastSynced: Date?
    @Published private(set) var catalogMetadata: ServerTokenCatalog?
    let authentication: GodAuthentication

    var syncIsAvailable: Bool {
        !store.isDemo && !store.isStopped && !isSyncing && !preparing && !journalReadFailed &&
            profile != nil && authentication.hasSession
    }

    var accountWebURL: URL {
        authentication.token?.configuration.resolvedAccountWebURL ?? URL(string: "https://account.robby.wang/")!
    }
    private let base: URL
    private let localDefaults: UserDefaults
    private let startTimers: Bool
    private let journalLoader: @Sendable (URL) -> GodSyncJournalLoad
    private var profile: URL?
    private var epoch = 0
    private var applying = false
    private var preparing = false
    private var journalReadFailed = false
    private var journal = GodSyncJournal() {
        didSet {
            if pendingRecordCount != journal.pending.count { pendingRecordCount = journal.pending.count }
        }
    }
    private var persistedJournal: GodSyncJournal?
    private(set) var journalWriteCount = 0
    private(set) var syncFailures = 0
    @Published private(set) var syncRetryAt: Date?
    var now: () -> Date = Date.init
    private var canonicalAccounts: [String: SyncJSON] = [:]
    private var sharedAccounts: [String: SyncJSON] = [:]
    private var syncTimer: Timer?
    private var editTask: Task<Void, Never>?
    private static let godID = CloudQuotaSource.godID
    private static let sharedID = CloudQuotaSource.sharedID

    init(directory: URL? = nil, defaults: UserDefaults = .standard, http: GodHTTP = GodHTTP(), storage: GodSessionStorage = .live, startTimers: Bool = true,
         startInDemo: Bool = false,
         journalLoader: @escaping @Sendable (URL) -> GodSyncJournalLoad = { GodSyncJournalLoader.load($0) }) {
        base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TokenBar")
        localDefaults = defaults; self.startTimers = startTimers; self.journalLoader = journalLoader
        store = AppStore(directory: base, startTimers: startTimers, defaults: defaults, startInDemo: startInDemo)
        if !startInDemo {
            TokenBarMCPActiveProfile.save(activeDirectory: base, isCloudProfile: false, in: base)
        }
        authentication = GodAuthentication(directory: base, http: http, storage: storage, loadConnection: !startInDemo)
        authentication.onSignIn = { [weak self] user, config in try await self?.activate(user, configuration: config) }
        authentication.onSignOut = { [weak self] in self?.returnToLocal() }
        store.sessionIsChanging = { [weak self] in
            self?.preparing == true || self?.authentication.isSigningIn == true
        }
        if startInDemo {
            store.deferredStartup = { [weak self] in
                guard let self else { return }
                self.authentication.loadSavedConnection()
                guard self.startTimers else { return }
                self.store.initialRestoreTask = Task { [weak self] in
                    guard let self, !self.store.isStopped else { return }
                    await self.store.recoverOAuthCredentials()
                    guard !self.store.isStopped else { return }
                    await self.authentication.restore()
                }
                Task { [weak self] in await self?.store.refreshScheduler.refresh(bypassBackoff: false) }
            }
        } else if startTimers {
            store.initialRestoreTask = Task { await authentication.restore() }
        }
    }

    private func activate(_ user: GodUser, configuration: GodConfiguration) async throws {
        guard authentication.user == user, authentication.hasSession, !store.isDemo, !store.isStopped else { throw CancellationError() }
        epoch += 1; let run = epoch
        preparing = true
        defer { if run == epoch { preparing = false } }
        let migration = user.quotaAccess ? try store.storeCloudSync.exportCloudRecords() : [:]
        let bindings = store.accounts.map { account in
            MigrationBinding(key: store.storeCloudSync.cloudKey(account), sourceAccountID: account.sourceAccountID,
                email: store.accountRegistry.accountEmail(account), epoch: store.readings[account.id]?.resetHistoryIdentity,
                registered: account.snapshotSourceID.map { authentication.connection?.migrationSourceIDs?.contains($0) == true } ?? false)
        }
        let identity = GodAuthentication.digest(configuration.apiURL + "\n" + user.id)
        let directory = base.appendingPathComponent("GodProfiles").appendingPathComponent(identity)
        let existed = ["snapshot-sources.json", "cloud-sources.json", "accounts.json"].contains { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
        let defaults = UserDefaults(suiteName: "wang.robby.tokenbar.god." + GodAuthentication.digest(directory.path))!
        let localLayout = !existed && profile == nil && user.quotaAccess &&
            defaults.object(forKey: AppStore.menuSelectionKey) == nil &&
            !FileManager.default.fileExists(atPath: directory.appendingPathComponent("menu-presets.json").path)
            ? store.menuPresetsController.localLayout() : nil
        if !user.quotaAccess {
            var blocked = Set(defaults.stringArray(forKey: "blockedQuotaSourceIDs.v1") ?? [])
            blocked.insert(Self.godID.uuidString)
            defaults.set(blocked.sorted(), forKey: "blockedQuotaSourceIDs.v1")
        }
        let stateFile = directory.appendingPathComponent("sync-journal.json")
        // Invalidate old work before suspension. Only value data crosses the
        // detached task boundary; no workspace or AppStore state is captured.
        stopSyncSchedule()
        editTask?.cancel(); editTask = nil
        let loader = journalLoader
        let loaded = await Task.detached(priority: .userInitiated) { loader(stateFile) }.value
        try Task.checkCancellation()
        guard epoch == run, authentication.user == user, authentication.hasSession else { return }
        journal = loaded.journal
        journalReadFailed = loaded.failed
        persistedJournal = loaded.existed && !loaded.failed ? loaded.journal : nil
        syncFailures = 0; syncRetryAt = nil
        profile = directory; canonicalAccounts = [:]; sharedAccounts = [:]; catalogMetadata = nil
        isSyncing = false; applying = false; lastSynced = nil; syncMessage = nil; quotaMessage = nil
        // Never replay pre-upgrade menu edits, even when the first GET fails.
        let missingAccounts = journal.initialized && !FileManager.default.fileExists(atPath: directory.appendingPathComponent("accounts.json").path)
        if !journalReadFailed, missingAccounts || loaded.removedLocalMenuRecords {
            // Catalog discovery may recreate accounts.json before the first sync.
            // Persist this distinction first so even an offline restart cannot
            // turn missing local bindings into deletions of other devices' copies.
            if missingAccounts { journal.forgetMissingLocalBindings() }
            if loaded.removedLocalMenuRecords { persistedJournal = nil }
            do { try persistJournal() }
            catch {
                // Do not let callbacks from a still-local store write into this profile.
                profile = nil
                syncMessage = GodError.storage.localizedDescription
                throw GodError.storage
            }
        }
        if journalReadFailed { syncMessage = "本机同步记录未能读取，原文件已保留。" }
        syncSwitches = defaults.object(forKey: "syncSwitches.v1") == nil || defaults.bool(forKey: "syncSwitches.v1")
        await store.switchProfile(to: StoreProfile(directory: directory, defaults: defaults,
            cloudSources: CloudQuotaSource.profileSources(directory: directory),
            beforeSourceRefresh: { [weak self] sourceID in
                guard sourceID == Self.godID else { return nil }
                return await self?.refreshQuotas(run: run)
            }, onSavedStateChange: { [weak self] in self?.captureLocalEdits() }))
        guard epoch == run else { return }
        TokenBarMCPActiveProfile.save(activeDirectory: directory, isCloudProfile: true, in: base, now: now())
        if !user.quotaAccess { quarantineQuotas() }
        if localLayout != nil { store.menuPresetsController.reserveLocalSeed() }
        await store.refreshScheduler.refresh()
        guard epoch == run else { return }
        // Only the authenticated quota owner may migrate this Mac's pre-login
        // records. Other God subjects always start from their own cloud profile.
        let mapping = migrationMapping(bindings)
        if let localLayout { store.menuPresetsController.finishLocalSeed(localLayout, mapping: mapping) }
        let seeds = !existed && user.quotaAccess ? remapMigration(migration, mapping: mapping) : [:]
        preparing = false
        await synchronize(seeds: seeds)
        if startTimers, run == epoch {
            startSyncSchedule(run: run)
        }
    }

    private func startSyncSchedule(run: Int) {
        stopSyncSchedule()
        store.refreshScheduler.onIdleChange = { [weak self] paused in
            guard let self, self.epoch == run else { return }
            if paused {
                self.syncTimer?.invalidate(); self.syncTimer = nil
            } else {
                self.armSyncTimer(run: run)
                Task { @MainActor [weak self] in
                    guard let self, self.epoch == run, !self.store.refreshScheduler.pausedForSleep else { return }
                    await self.synchronize()
                }
            }
        }
        armSyncTimer(run: run)
    }

    private func armSyncTimer(run: Int) {
        syncTimer?.invalidate()
        guard !store.refreshScheduler.pausedForSleep else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self, self.epoch == run, self.syncTimer === timer else { return }
                await self.synchronize()
            }
        }
        timer.tolerance = 2.5
        syncTimer = timer
    }

    private func stopSyncSchedule() {
        store.refreshScheduler.onIdleChange = nil
        syncTimer?.invalidate(); syncTimer = nil
    }

    private struct MigrationBinding {
        var key: String
        var sourceAccountID: String
        var email: String?
        var epoch: String?
        var registered: Bool
    }

    private func migrationMapping(_ bindings: [MigrationBinding]) -> [String: String] {
        var mapping: [String: String] = [:]
        for account in bindings {
            let key = "god:" + account.sourceAccountID
            guard let canonical = canonicalAccounts["a:" + key] else { continue }
            let sameEmail = account.email.map { canonical["reading"]?["email"]?.string?.lowercased() == $0.lowercased() } ?? false
            let sameEpoch = account.epoch.map { canonical["reading"]?["resetHistoryIdentity"]?.string == $0 } ?? false
            let registeredSource = account.registered
            guard sameEmail || sameEpoch || registeredSource else { continue }
            mapping[account.key] = key
        }
        return mapping
    }

    private func remapMigration(_ records: [String: SyncJSON], mapping: [String: String]) -> [String: SyncJSON] {
        func remap(_ value: SyncJSON) -> SyncJSON {
            switch value {
            case .string(let text): return .string(mapping[text] ?? text)
            case .array(let values): return .array(values.map(remap))
            case .object(let values): return .object(Dictionary(values.map { (mapping[$0.key] ?? $0.key, remap($0.value)) }, uniquingKeysWith: { _, last in last }))
            default: return value
            }
        }
        var result: [String: SyncJSON] = [:]
        for (key, value) in records {
            let prefix = String(key.prefix(2)), id = String(key.dropFirst(2))
            let nextKey = prefix + (mapping[id] ?? id)
            var mapped = remap(value)
            if prefix == "a:", let mappedID = mapping[id], var object = mapped.object {
                object["source"] = .string("god"); object["accountID"] = .string(mappedID); mapped = .object(object)
            }
            result[nextKey] = mapped
        }
        return result
    }

    private func refreshQuotas(run: Int) async -> ProviderError? {
        guard epoch == run, profile != nil, let user = authentication.user else { return nil }
        guard user.quotaAccess else { quarantineQuotas(); return .needsAuth }
        let range = store.trendRange
        do {
            let response = try await authentication.request(path: range.godPath, limit: ProviderClient.maximumBytes)
            if response.status == 429 || response.status == 503 {
                quotaMessage = response.status == 429 ? "工作台暂时限制读取频率，稍后自动刷新。" : "工作台额度暂不可用，稍后自动刷新。"
                return .rateLimited(retryAfter: response.retryAt.map { max(0, $0.timeIntervalSinceNow) })
            }
            guard response.status == 200 else { throw response.status == 403 ? GodError.denied : .unavailable }
            let envelope = try JSONSerialization.jsonObject(with: response.data) as? [String: Any]
            guard envelope?["historyRange"] as? String == range.rawValue ||
                    (range == .hour && envelope?["historyRange"] == nil) else { throw GodError.invalidResponse }
            guard let source = store.cloudQuotaSources[Self.godID]?.source else { throw GodError.invalidResponse }
            let catalog = try SnapshotCatalog.parse(response.data, source: SnapshotSource.locationKey(source.connection), at: Date())
            guard epoch == run, !store.isDemo, store.trendRange == range else { return nil }
            catalogMetadata = catalog.serverCatalog
            store.setCloudCatalog(catalog, sourceID: Self.godID)
            store.accountRegistry.setQuotaSourceAuthorization(Self.godID, allowed: true)
            var records: [String: SyncJSON] = [:]
            for entry in catalog.entries where entry.shouldDiscover {
                let config = AccountConfig(provider: .snapshot, name: entry.serviceLabel, method: .snapshotFile,
                    location: "", sourceAccountID: entry.id, serviceLabel: entry.serviceLabel, displayOrder: entry.displayOrder)
                records["a:god:" + entry.id] = try GodSyncProjection.record(account: config, key: "god:" + entry.id, reading: entry.reading)
            }
            canonicalAccounts = records
            if let source = store.snapshotSources.first(where: { $0.id == Self.godID }) {
                try store.storeCloudSync.promoteSyncedGodAccounts(Set(records.keys.map { String($0.dropFirst(2)) }), source: source.connection)
            }
            if quotaMessage != nil { quotaMessage = nil }
            return nil
        } catch is CancellationError { return .unavailable }
        catch {
            guard epoch == run else { return nil }
            if error as? GodError == .signedOut { authentication.signOut() }
            else if error as? GodError == .denied { quarantineQuotas() }
            else if error as? GodError == .timedOut { quotaMessage = "工作台额度刷新超时，旧读数保留原采集时间。" }
            else { quotaMessage = "工作台额度暂时无法刷新，旧读数保留原采集时间。" }
            return error as? GodError == .signedOut || error as? GodError == .denied ? .needsAuth : .unavailable
        }
    }

    private func quarantineQuotas() {
        canonicalAccounts = [:]
        store.accountRegistry.setQuotaSourceAuthorization(Self.godID, allowed: false)
        store.setCloudCatalog(nil, sourceID: Self.godID)
        quotaMessage = "额度授权暂不可用，稍后刷新会重新验证。"
    }

    private func localRecords() throws -> [String: SyncJSON] {
        var records = try store.storeCloudSync.exportCloudRecords()
        // Read-only replicas retain the originating device's identity guards;
        // they must not echo their local cache path-derived identity upstream.
        for account in store.accounts where account.snapshotSourceID == Self.sharedID {
            let key = "a:" + store.storeCloudSync.cloudKey(account)
            if let original = sharedAccounts[key] { records[key] = original }
        }
        for (key, value) in canonicalAccounts { records[key] = value }
        records = store.storeCloudSync.preservingAccountSwitches(in: records, syncSwitches: syncSwitches)
        if !syncSwitches { records = records.filter { !$0.key.hasPrefix("s:") } }
        return records
    }
    private func captureLocalEdits() {
        guard profile != nil, !journalReadFailed, !applying, !preparing, !store.isDemo else { return }
        let previous = journal
        do {
            if !store.storePersistence.hasCompleteAccountList { journal.forgetMissingLocalBindings() }
            journal.capture(try localRecords(), switches: syncSwitches)
            guard journal != previous else { return }
            try persistJournal()
        } catch { syncMessage = GodError.storage.localizedDescription; return }
        guard journal.initialized, !journal.pending.isEmpty else { return }
        let hasImmediateIntent = !journal.enabledEdits.isEmpty || journal.pending.contains { key, value in
            !key.hasPrefix("a:") || value == .null
        }
        guard hasImmediateIntent else { return }
        editTask?.cancel()
        editTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000); try Task.checkCancellation(); self?.editTask = nil; await self?.synchronize() }
            catch { }
        }
    }

    func setSyncSwitches(_ enabled: Bool) {
        guard profile != nil, !store.isDemo, !preparing, !journalReadFailed else { return }
        syncSwitches = enabled; store.preferences.set(enabled, forKey: "syncSwitches.v1")
        journal.discardSwitchEdits()
        do {
            // Enabling follows the shared layout first; disabling keeps the
            // current local layout and drops unsent switch-only mutations.
            if enabled {
                applying = true
                try store.storeCloudSync.applyCloudRecords(journal.remote.records.filter { $0.key.hasPrefix("s:") || $0.key.hasPrefix("a:") }, switches: true)
                applying = false
            }
            journal.baseline = try localRecords(); try persistJournal()
        } catch { applying = false; syncMessage = GodError.storage.localizedDescription }
        Task { await synchronize() }
    }

    func synchronize(seeds: [String: SyncJSON] = [:]) async {
        guard syncIsAvailable else { return }
        guard syncRetryAt.map({ $0 <= now() }) ?? true else { return }
        let run = epoch
        var serverRetryAt: Date?
        isSyncing = true
        defer { if epoch == run { isSyncing = false } }
        do {
            if journal.initialized {
                if !store.storePersistence.hasCompleteAccountList { journal.forgetMissingLocalBindings() }
                journal.capture(try localRecords(), switches: syncSwitches)
                // Persist intent even if the first GET fails or the app exits during it.
                try persistJournal()
            }
            var nextDocument: GodSyncDocument?
            for attempt in 0..<4 {
                serverRetryAt = nil
                let remote: GodSyncDocument
                if let newest = nextDocument {
                    remote = newest
                    nextDocument = nil
                } else {
                    let response = try await authentication.request(path: "/sync")
                    guard epoch == run, !store.isDemo else { return }
                    serverRetryAt = response.retryAt
                    guard response.status == 200 else { throw GodError.unavailable }
                    remote = try JSONDecoder().decode(GodSyncDocument.self, from: response.data).shared
                    try remote.validate()
                }
                journal.rebase(remote, switches: syncSwitches)
                journal.reconcileConfirmedRecords(switches: syncSwitches)
                if !journal.initialized {
                    if remote.revision == 0 {
                        journal.pending = GodSyncDocument.sharedRecords(seeds).filter { syncSwitches || !$0.key.hasPrefix("s:") }
                        try applyRemote(journal.pending, run: run)
                        for (key, value) in try localRecords() where journal.pending[key] == nil { journal.pending[key] = value }
                    } else {
                        try applyRemote(remote.records, run: run)
                        for (key, value) in try localRecords() where remote.records[key] == nil && !key.hasPrefix("s:") && !key.hasPrefix("p:") { journal.pending[key] = value }
                    }
                    journal.initialized = true
                } else {
                    try applyRemote(remote.records.filter { journal.pending[$0.key] == nil }, run: run)
                }
                guard epoch == run else { return }
                journal.baseline = try localRecords(); try persistJournal()
                if journal.pending.isEmpty { syncSucceeded(); return }
                let patch = journal.patch(switches: syncSwitches)
                serverRetryAt = nil
                let result = try await authentication.request(path: "/sync", method: "PATCH", body: JSONEncoder().encode(patch))
                guard epoch == run, !store.isDemo else { return }
                serverRetryAt = result.retryAt
                if result.status == 409 {
                    if attempt == 3 { throw GodError.unavailable }
                    // Current servers already send the authoritative revision. Older
                    // servers with an empty conflict envelope still need another GET.
                    nextDocument = GodSyncDocument.conflictState(result.data, newerThan: patch.baseRevision)
                    continue
                }
                if result.status == 400,
                   let error = try? JSONDecoder().decode([String: String].self, from: result.data),
                   error["error"] == "invalid_sync_data" {
                    throw GodError.syncRejected
                }
                guard result.status == 200 else { throw GodError.unavailable }
                let accepted = try JSONDecoder().decode(GodSyncDocument.self, from: result.data).shared; try accepted.validate()
                guard journal.acknowledge(patch, document: accepted) else { throw GodError.invalidResponse }
                try applyRemote(accepted.records.filter { journal.pending[$0.key] == nil }, run: run)
                journal.baseline = try localRecords(); try persistJournal()
                if journal.pending.isEmpty { syncSucceeded(); return }
                // The complete response is also the base of the next batch.
                nextDocument = accepted
            }
            syncMessage = "剩余内容将在下次同步继续。"
        } catch is CancellationError { }
        catch {
            guard epoch == run, !store.isDemo else { return }
            syncFailures = min(syncFailures + 1, 6)
            syncRetryAt = max(now().addingTimeInterval(min(300, 15 * pow(2, Double(syncFailures - 1)))), serverRetryAt ?? .distantPast)
            if error as? GodError == .signedOut { authentication.signOut() }
            else { syncMessage = (error as? GodError ?? .unavailable).localizedDescription }
        }
    }

    private func applyRemote(_ records: [String: SyncJSON], run: Int) throws {
        guard profile != nil, epoch == run else { return }
        applying = true
        defer { if epoch == run { applying = false } }
        var cache: [SyncJSON] = []
        let activeKeys = Set(canonicalAccounts.keys).union(store.accounts.filter { $0.snapshotSourceID != Self.sharedID }.map { "a:" + store.storeCloudSync.cloudKey($0) })
        for (key, value) in records where key.hasPrefix("a:") {
            if value == .null {
                sharedAccounts.removeValue(forKey: key)
                for account in store.accounts where account.snapshotSourceID == Self.sharedID && "a:" + store.storeCloudSync.cloudKey(account) == key { store.accountRegistry.remove(account) }
            } else { sharedAccounts[key] = value }
        }
        for (key, value) in sharedAccounts where !activeKeys.contains(key) {
            if let portable = try? GodSyncProjection.portableAccount(value) { cache.append(portable) }
        }
        let snapshot = SyncJSON.object(["schemaVersion": .number(1), "accounts": .array(cache)])
        let data = try JSONEncoder().encode(snapshot)
        try store.feedCloudSnapshot(data, sourceID: Self.sharedID)
        try store.storeCloudSync.applyCloudRecords(records, switches: syncSwitches)
    }

    private func syncSucceeded() {
        syncFailures = 0; syncRetryAt = nil; lastSynced = now(); syncMessage = nil
    }

    private func persistJournal() throws {
        guard let profile, journal != persistedJournal else { return }
        let bytes = try JSONEncoder().encode(journal)
        guard bytes.count <= 64 * 1024 * 1024 else { throw GodError.storage }
        try GodAuthentication.savePrivate(bytes, to: profile.appendingPathComponent("sync-journal.json"))
        persistedJournal = journal
        journalWriteCount += 1
    }
    private func returnToLocal() {
        epoch += 1; stopSyncSchedule(); editTask?.cancel(); editTask = nil
        persistedJournal = nil; syncFailures = 0; syncRetryAt = nil
        profile = nil; journal = GodSyncJournal(); journalReadFailed = false; canonicalAccounts = [:]; sharedAccounts = [:]; catalogMetadata = nil
        isSyncing = false; preparing = false; applying = false; lastSynced = nil; syncMessage = nil; quotaMessage = nil; syncSwitches = true
        store.reloadProfile(StoreProfile(directory: base, defaults: localDefaults))
        TokenBarMCPActiveProfile.save(activeDirectory: base, isCloudProfile: false, in: base, now: now())
        if startTimers {
            let run = epoch
            Task { [weak self] in
                guard let self, self.epoch == run else { return }
                await self.store.refreshScheduler.refresh()
            }
        }
    }
    func stop() { epoch += 1; store.stop(); stopSyncSchedule(); editTask?.cancel() }
}
