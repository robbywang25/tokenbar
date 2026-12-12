import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class StoreCloudSync {
    unowned let store: AppStore
    init(store: AppStore) { self.store = store }

    func cloudKey(_ account: AccountConfig) -> String {
        if let key = account.cloudAccountID { return key }
        if account.snapshotSourceID == store.godSourceID, store.godSourceID != nil { return "god:" + account.sourceAccountID }
        if account.snapshotSourceID == store.syncedSourceID, store.syncedSourceID != nil { return account.sourceAccountID }
        return "local:" + account.id.uuidString.lowercased()
    }
    func exportCloudRecords() throws -> [String: SyncJSON] {
        guard !store.isDemo else { throw CancellationError() }
        try store.storePersistence.requireWritableAccounts()
        var records: [String: SyncJSON] = [:]
        for account in store.accounts {
            let key = cloudKey(account)
            let bound = store.readingCache[account.id]?.sourceSignature == AccountEmail.sourceSignature(account)
            var reading = bound ? store.readingCache[account.id]?.reading : nil
            if reading?.hasVisibleQuota != true, let saved = store.readingCache[account.id]?.menu, saved.matches(account, current: reading) {
                reading = saved.reading; reading?.status = .stale
            }
            var record = try GodSyncProjection.record(account: account, key: key, reading: reading)
            if case .object(var fields) = record { fields["enabled"] = .bool(account.enabled); record = .object(fields) }
            records["a:" + key] = record
            // Future schedules already travel in the latest reading. Unioning
            // them as history could revive a subsequently corrected deadline.
            let history = store.resetCalendarHistory.records(for: account, reading: store.readingCache[account.id]?.reading).filter { $0.resetsAt <= store.now }
            if !history.isEmpty {
                var value: [String: SyncJSON] = ["kind": .string("history"), "accountID": .string(key), "events": try SyncJSON.encode(history)]
                if let epoch = GodSyncProjection.epoch(reading) { value["epoch"] = .string(epoch) }
                if let email = store.accountRegistry.accountEmail(account) { value["emailDigest"] = .string(GodAuthentication.digest(email.lowercased())) }
                records["h:" + key] = .object(value)
            }
        }
        func preference(_ name: String, _ value: SyncJSON) { records["p:" + name] = .object(["kind": .string("preference"), "name": .string(name), "value": value]) }
        func setting(_ name: String, _ value: SyncJSON) { records["s:" + name] = .object(["kind": .string("switch"), "name": .string(name), "value": value]) }
        preference("refreshSeconds", .number(store.refreshSeconds)); preference("calendarTimeZone", .string(store.calendarTimeZoneID))
        // Only the two rules live outside NoticePreferences. Never serialize
        // the entire insight preferences, which include local account UUIDs.
        guard var notices = try SyncJSON.encode(store.noticePreferences).object else { throw GodError.storage }
        notices["thresholds"] = try SyncJSON.encode(store.insightPreferences.thresholds)
        notices["expiryHours"] = .number(Double(store.insightPreferences.expiryHours))
        setting("menuBarNoticePreferences", .object(notices))
        setting("showsAgentPrefix", .bool(store.showsAgentPrefix)); setting("expiryAlertsEnabled", .bool(store.expiryAlertsEnabled))
        setting("menuQuotaSelection", try MenuPresetsSync.encodeMenuSelection(store: store))
        try store.menuPresetsController.requireReadable()
        if !store.menuPresetsController.isAwaitingSeed { setting("menuPresets", try MenuPresetsSync.encode(store: store)) }
        setting("enabledAccounts", .object(Dictionary(store.accounts.map { (cloudKey($0), SyncJSON.bool($0.enabled)) }, uniquingKeysWith: { _, last in last })))
        let excluded = store.snapshotSources.flatMap { source -> [String] in
            if source.id == store.godSourceID { return source.excludedAccountIDs.map { "god:" + $0 } }
            if source.id == store.syncedSourceID { return Array(source.excludedAccountIDs) }
            return []
        }
        setting("excludedAccountIDs", .array(excluded.sorted().map(SyncJSON.string)))
        if let source = store.snapshotSources.first(where: { $0.id == store.godSourceID }) { setting("autoDiscoverGodAccounts", .bool(source.discoversAccounts)) }
        return records
    }
    // Read-only quota metadata may replace the reading, never this device's account switch.
    func preservingAccountSwitches(in records: [String: SyncJSON], syncSwitches: Bool) -> [String: SyncJSON] {
        var result = records
        let enabled = Dictionary(store.accounts.map { ("a:" + cloudKey($0), $0.enabled) }, uniquingKeysWith: { _, last in last })
        for (key, record) in result where key.hasPrefix("a:") {
            guard case .object(var fields) = record else { continue }
            if syncSwitches, let value = enabled[key] { fields["enabled"] = .bool(value) }
            if !syncSwitches { fields.removeValue(forKey: "enabled") }
            result[key] = .object(fields)
        }
        return result
    }

    func applyCloudRecords(_ records: [String: SyncJSON], switches: Bool) throws {
        guard !store.isDemo else { throw CancellationError() }
        try store.storePersistence.requireWritableAccounts()
        if let value = records["p:refreshSeconds"]?["value"]?.number { store.updateRefreshInterval(value) }
        if let value = records["p:calendarTimeZone"]?["value"]?.string { store.setCalendarTimeZone(value) }
        for account in store.accounts {
            let key = cloudKey(account)
            guard let value = records["h:" + key], value["kind"] == .string("history"),
                  let events = value["events"], let incoming = try? events.decode([QuotaResetRecord].self) else { continue }
            let current = store.readingCache[account.id]?.reading
            let metadataReading = records["a:" + key]?["reading"].flatMap { try? GodSyncProjection.decodeReading($0) }
            let reference = account.snapshotSourceID == store.syncedSourceID ? metadataReading : current
            if let old = value["epoch"]?.string, let active = GodSyncProjection.epoch(reference), old != active { continue }
            if let old = value["emailDigest"]?.string, let email = AccountEmail.validated(reference?.email), old != GodAuthentication.digest(email.lowercased()) { continue }
            store.resetCalendarHistory.mergeSynced(incoming, account: account, reading: current, at: store.now)
        }
        store.storePersistence.persistResetCalendarHistoryIfNeeded()
        guard switches else { store.menuPresetsController.completeInitialCloudApply(); store.publishWidgetSnapshot(); return }
        if let value = records["s:showsAgentPrefix"]?["value"]?.bool { store.menuBarPresenter.setShowsAgentPrefix(value) }
        try applyNoticeRules(records)
        var updated = store.accounts
        let legacyEnabled = records["s:enabledAccounts"]?["value"]?.object ?? [:]
        for index in updated.indices {
            let key = cloudKey(updated[index])
            if let enabled = records["a:" + key]?["enabled"]?.bool ?? legacyEnabled[key]?.bool { updated[index].enabled = enabled }
        }
        if updated != store.accounts {
            let reenables = zip(store.accounts, updated).filter { !$0.0.enabled && $0.1.enabled }.map { $0.1 }
            try store.storePersistence.save(updated, name: "accounts.json")
            store.accounts = updated
            store.revision += 1
            if !reenables.isEmpty {
                let generation = store.profileGeneration
                Task { [weak store] in
                    guard let store, store.profileGeneration == generation, !store.isStopped else { return }
                    await store.recoverOAuthCredentials(for: reenables)
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    await store.refreshScheduler.refresh()
                }
            }
        }
        if let values = records["s:excludedAccountIDs"]?["value"]?.array {
            let ids = Set(values.compactMap(\.string))
            for index in store.snapshotSources.indices {
                if store.snapshotSources[index].id == store.godSourceID { store.snapshotSources[index].excludedAccountIDs = Set(ids.filter { $0.hasPrefix("god:") }.map { String($0.dropFirst(4)) }) }
                if store.snapshotSources[index].id == store.syncedSourceID { store.snapshotSources[index].excludedAccountIDs = ids }
            }
            try store.storePersistence.save(store.snapshotSources, name: "snapshot-sources.json")
            for account in store.accounts where ids.contains(cloudKey(account)) { store.accountRegistry.remove(account) }
        }
        if let value = records["s:autoDiscoverGodAccounts"]?["value"]?.bool, let godSourceID = store.godSourceID { store.accountRegistry.setAccountDiscovery(godSourceID, enabled: value) }
        // Install saved references before pruning selections for removed accounts.
        if let value = records["s:menuPresets"]?["value"] { try MenuPresetsSync.apply(value, store: store) }
        if let choices = records["s:menuQuotaSelection"]?["value"]?.array {
            store.menuQuotaSelection = try MenuPresetsSync.decodeMenuSelection(choices, store: store)
            store.menuBarPresenter.rememberMenuChoices()
        }
        store.menuPresetsController.completeInitialCloudApply()
        store.publishWidgetSnapshot()
    }
    private func applyNoticeRules(_ records: [String: SyncJSON]) throws {
        var local = store.insightPreferences
        if let payload = records["s:menuBarNoticePreferences"]?["value"] {
            let notices = try payload.decode(NoticePreferences.self)
            // Older unified records do not carry either rule. Keep this Mac's
            // values until an explicit choice arrives from a newer client.
            if let levels = payload["thresholds"] { local.thresholds = try levels.decode([Int].self) }
            if let advance = payload["expiryHours"] { local.expiryHours = try advance.decode(Int.self) }
            let normalized = local.normalized()
            guard local.thresholds.count == normalized.thresholds.count,
                  local.expiryHours == normalized.expiryHours, notices == notices.normalized() else { throw GodError.invalidResponse }
            store.storeInsights.updateInsightPreferences(normalized)
            store.storeInsights.updateNoticePreferences(notices)
        } else {
            if let flag = records["s:expiryAlertsEnabled"]?["value"]?.bool { store.storeInsights.setExpiryAlertsEnabled(flag) }
            if let payload = records["s:quotaInsightPreferences"]?["value"] {
                let legacy = try payload.decode(QuotaInsightPreferences.self)
                local.passiveNotices = legacy.passiveNotices
                local.quietStart = legacy.quietStart; local.quietEnd = legacy.quietEnd
                local.thresholds = legacy.thresholds; local.expiryHours = legacy.expiryHours
                store.storeInsights.updateInsightPreferences(local)
            }
        }
    }

    func promoteSyncedGodAccounts(_ known: Set<String>, source: AccountConfig) throws {
        try store.storePersistence.requireWritableAccounts()
        var changed = false
        for index in store.accounts.indices {
            let account = store.accounts[index], key = cloudKey(account)
            guard account.snapshotSourceID == store.syncedSourceID, key.hasPrefix("god:"), known.contains(key) else { continue }
            store.accounts[index].location = source.location
            store.accounts[index].sourceAccountID = String(key.dropFirst(4))
            store.accounts[index].snapshotSourceID = store.godSourceID
            store.accounts[index].cloudAccountID = key
            changed = true
        }
        if changed { try store.storePersistence.save(store.accounts, name: "accounts.json") }
    }
    func importCloudCatalog(_ catalog: SnapshotCatalog, sourceID: UUID) throws {
        try store.storePersistence.requireWritableAccounts()
        guard let source = store.snapshotSources.first(where: { $0.id == sourceID }) else { throw GodError.invalidResponse }
        guard source.discoversAccounts || store.accounts.contains(where: { $0.snapshotSourceID == sourceID && $0.enabled }) else { return }
        let owned = store.accounts.filter { $0.snapshotSourceID == sourceID }
        let existing = Set(owned.map(\.sourceAccountID))
        let added = catalog.entries.filter { source.discoversAccounts && $0.shouldDiscover && !source.excludedAccountIDs.contains($0.id) }.map(\.id)
        let removed = owned.contains { source.excludedAccountIDs.contains($0.sourceAccountID) }
        // Parsed catalogs have unique IDs; share the lookup across both import paths.
        let entriesByID = Dictionary(catalog.entries.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        if !removed, Set(added).isSubset(of: existing), owned.allSatisfy({ account in
            guard account.enabled else { return true }
            return entriesByID[account.sourceAccountID].map {
                store.readingCache[account.id]?.reading == $0.reading && account.serviceLabel == $0.serviceLabel && account.displayOrder == $0.displayOrder
            } ?? true
        }) {
            try persistImportedSnapshot()
            return
        }
        store.revision += 1
        guard store.accountRegistry.reconcileSnapshotAccounts([sourceID: catalog]) else { throw PersistenceError.unavailable }
        for account in store.accounts where account.snapshotSourceID == sourceID && account.enabled {
            if let reading = entriesByID[account.sourceAccountID]?.reading {
                store.storePersistence.recordResetHistory(account: account, previous: store.readingCache[account.id]?.reading, next: reading)
                store.setReading(reading, for: account)
            }
        }
        store.accountRegistry.rememberAccountEmails(); store.menuBarPresenter.rememberMenuReadings(); store.menuBarPresenter.rememberMenuChoices()
        try persistImportedSnapshot()
        store.publishWidgetSnapshot()
    }

    private func persistImportedSnapshot() throws {
        // A matching in-memory snapshot may be a retry after a failed disk write.
        let readingsSaved = store.storePersistence.persistReadings()
        let historySaved = store.storePersistence.persistResetCalendarHistoryIfNeeded()
        guard readingsSaved, historySaved else { throw PersistenceError.unavailable }
    }

}
