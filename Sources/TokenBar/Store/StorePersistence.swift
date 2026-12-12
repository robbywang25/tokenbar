import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class StorePersistence {
    unowned let store: AppStore
    private var accountsFileMissing = false
    var hasCompleteAccountList: Bool { !accountsFileMissing && !store.accountsReadFailed }
    init(store: AppStore) { self.store = store }

    func load() {
        defer { store.publishWidgetSnapshot() }
        store.calendarTimeZoneID = store.defaults.string(forKey: "resetCalendarTimeZone.v1") ?? "local"
        store.calendarCodingOnly = store.defaults.bool(forKey: "resetCalendarCodingOnly.v1")
        store.calendarShowFiveHour = store.defaults.object(forKey: "resetCalendarShowFiveHour.v1") == nil
            || store.defaults.bool(forKey: "resetCalendarShowFiveHour.v1")
        store.calendarHideExpired = store.defaults.bool(forKey: "resetCalendarHideExpired.v1")
        let sourcesFile = PersistenceFile<[SnapshotSource]>(name: "snapshot-sources.json", validate: {
            guard $0.count <= 30, Set($0.map(\.id)).count == $0.count else { throw ProviderError.invalidData }
        })
        switch store.persistence.load(sourcesFile) {
        case .missing: store.snapshotSources = []; store.clearIssue(.snapshotSourcesUnreadable)
        case .loaded(let value): store.snapshotSources = value.filter { !CloudQuotaSource.stableIDs.contains($0.id) }; store.clearIssue(.snapshotSourcesUnreadable)
        case .unreadable:
            store.snapshotSources = []; store.snapshotSourcesReadFailed = true
            store.setIssue(.snapshotSourcesUnreadable, "账号同步设置未能读取，原文件已保留。")
        }
        let accountsFile = PersistenceFile<RecoverableAccounts>(name: "accounts.json", validate: {
            guard $0.values.count <= 1_000, Set($0.values.map(\.id)).count == $0.values.count else { throw ProviderError.invalidData }
        })
        accountsFileMissing = false
        switch store.persistence.load(accountsFile) {
        case .missing: accountsFileMissing = true; store.accounts = []; store.clearIssue(.accountsUnreadable)
        case .loaded(let value):
            store.accounts = value.values
            if value.hadInvalidEntries {
                store.accountsReadFailed = true
                store.persistence.markUnreadable(name: "accounts.json")
                store.setIssue(.accountsUnreadable, AppIssue.accountsUnreadableMessage)
            } else { store.clearIssue(.accountsUnreadable) }
        case .unreadable:
            store.accounts = []; store.accountsReadFailed = true
            store.setIssue(.accountsUnreadable, AppIssue.accountsUnreadableMessage)
        }
        loadReadingCache()
        loadResetCalendarHistory()
        store.accountRegistry.rememberAccountEmails()
        store.menuBarPresenter.rememberMenuReadings()
        store.menuBarPresenter.rememberMenuChoices(persist: false)
        persistReadings()
    }
    func loadReadingCache() {
        store.readingCache = [:]
        store.hasReadingCache = false
        switch store.persistence.load(ReadingCache.file) {
        case .loaded(let saved):
            store.hasReadingCache = true
            for account in store.accounts {
                guard let record = saved[account.id.uuidString],
                      record.sourceSignature == AccountEmail.sourceSignature(account) else { continue }
                store.readingCache[account.id] = record
            }
            store.clearIssue(.readingCacheUnreadable)
        case .unreadable:
            store.setIssue(.readingCacheUnreadable, "读数缓存未能读取，原文件已保留。")
        case .missing:
            store.clearIssue(.readingCacheUnreadable)
            let current: [UUID: AccountReading] = loadLegacyCache("readings.json", key: .legacyReadingsUnreadable)
            let menu: [UUID: MenuReadingCache] = loadLegacyCache("menu-readings.json", key: .legacyMenuReadingsUnreadable)
            let emails: [UUID: RememberedAccountEmail] = loadLegacyCache("account-emails.json", key: .legacyAccountEmailsUnreadable)
            store.hasReadingCache = !current.isEmpty || !menu.isEmpty || !emails.isEmpty
            for account in store.accounts {
                let signature = AccountEmail.sourceSignature(account)
                // Keep the old binding guard until all three files move atomically.
                guard emails[account.id].map({ $0.sourceSignature == signature }) != false,
                      menu[account.id].map({ $0.sourceSignature == signature }) != false else { continue }
                store.readingCache[account.id] = ReadingCache(sourceSignature: signature, reading: current[account.id],
                    menu: menu[account.id], email: emails[account.id])
            }
        }
    }
    func loadLegacyCache<Value: Codable>(_ name: String, key: AppIssue.Key) -> [UUID: Value] {
        switch store.persistence.load(PersistenceFile<[UUID: Value]>(name: name)) {
        case .missing: store.clearIssue(key); return [:]
        case .loaded(let value): store.clearIssue(key); return value
        case .unreadable:
            // Do not commit a partial migration that would hide recoverable legacy data.
            store.readingCacheMigrationBlocked = true
            store.setIssue(key, "旧读数缓存未能读取，原文件已保留，暂不保存合并缓存。")
            return [:]
        }
    }
    func loadResetCalendarHistory() {
        let decoded: ResetCalendarHistory
        store.resetCalendarHistoryReadFailed = false
        switch store.persistence.load(AppStore.resetHistoryFile) {
        case .missing: decoded = ResetCalendarHistory(); store.clearIssue(.resetHistoryUnreadable)
        case .loaded(let value): decoded = value; store.clearIssue(.resetHistoryUnreadable)
        case .unreadable:
            store.resetCalendarHistoryReadFailed = true
            store.resetCalendarHistory = ResetCalendarHistory()
            store.persistedResetCalendarHistory = store.resetCalendarHistory
            store.setIssue(.resetHistoryUnreadable, "重置历史未能读取，原文件已保留。")
            return
        }
        let cleaned = decoded.sanitized(accounts: store.accounts, readings: store.readings)
        store.resetCalendarHistory = cleaned
        if store.accounts.isEmpty && !decoded.accounts.isEmpty {
            // An unreadable account list must not be treated as deletion of the history file.
            store.persistedResetCalendarHistory = cleaned
            return
        }
        store.persistedResetCalendarHistory = decoded
        // Seed from the existing cache before the first network refresh can
        // replace it with a new cycle. This also persists imported source history.
        for account in store.accounts {
            if let reading = store.readingCache[account.id]?.reading {
                store.resetCalendarHistory.incorporate(account: account, previous: nil, next: reading, at: store.now)
            }
        }
        persistResetCalendarHistoryIfNeeded()
    }
    func recordResetHistory(account: AccountConfig, previous: AccountReading?, next: AccountReading) {
        guard !store.isDemo else { return }
        store.resetCalendarHistory.incorporate(account: account, previous: previous, next: next, at: store.now)
    }
    @discardableResult
    func persistResetCalendarHistoryIfNeeded() -> Bool {
        guard !store.isDemo else { return true }
        guard !store.accountsReadFailed, !store.resetCalendarHistoryReadFailed else { return false }
        // Retry failed writes even when the in-memory archive did not change.
        guard store.resetCalendarHistory != store.persistedResetCalendarHistory || store.issues.contains(where: { $0.key == .resetHistoryWriteFailed }) else { return true }
        do {
            if store.resetCalendarHistory.accounts.isEmpty { try store.persistence.remove(AppStore.resetHistoryFile) }
            else { try store.persistence.save(store.resetCalendarHistory, to: AppStore.resetHistoryFile) }
            store.persistedResetCalendarHistory = store.resetCalendarHistory
            store.clearIssue(.resetHistoryWriteFailed)
            return true
        } catch {
            store.setIssue(.resetHistoryWriteFailed, ResetCalendarHistory.persistenceError)
            return false
        }
    }
    func save<T: Encodable>(_ value: T, name: String) throws {
        if name == "accounts.json" { try requireWritableAccounts() }
        let issue: AppIssue.Key?
        let message: String
        switch name {
        case "accounts.json": issue = .accountsWriteFailed; message = "账号改动未能保存到本机。"
        case "snapshot-sources.json": issue = .snapshotSourcesWriteFailed; message = "账号同步设置未能保存。"
        case "quota-insights.json": issue = .insightsWriteFailed; message = "提醒记录未能保存到本机。"
        case ResetCalendarHistory.fileName: issue = .resetHistoryWriteFailed; message = ResetCalendarHistory.persistenceError
        default: issue = nil; message = "本机数据未能保存。"
        }
        do {
            if name == "snapshot-sources.json", let sources = value as? [SnapshotSource] {
                let cloud = sources.filter { store.cloudQuotaSources[$0.id] != nil }
                if !store.cloudQuotaSources.isEmpty { try store.persistence.save(cloud, to: AppStore.cloudSourcesFile) }
                var retained: [SnapshotSource] = []
                if case .loaded(let legacy) = store.persistence.load(PersistenceFile<[SnapshotSource]>(name: name)) {
                    retained = legacy.filter { CloudQuotaSource.stableIDs.contains($0.id) }
                }
                try store.persistence.save(sources.filter { !CloudQuotaSource.stableIDs.contains($0.id) } + retained, name: name)
            } else { try store.persistence.save(value, name: name, maximumBytes: name == ResetCalendarHistory.fileName ? ResetCalendarHistory.maximumStoredBytes : 2_097_152) }
            if name == "accounts.json" { accountsFileMissing = false }
            if name == "accounts.json", let configs = value as? [AccountConfig] {
                let signatures = Dictionary(configs.map { ($0.id, AccountEmail.sourceSignature($0)) }, uniquingKeysWith: { first, _ in first })
                store.readingCache = store.readingCache.filter { signatures[$0.key] == $0.value.sourceSignature }
            }
            if let issue { store.clearIssue(issue) }
        } catch {
            if let issue { store.setIssue(issue, message) }
            throw error
        }
    }
    func requireWritableAccounts() throws {
        guard !store.accountsReadFailed else {
            store.setIssue(.accountsUnreadable, AppIssue.accountsUnreadableMessage)
            throw AccountMutationError.accountsUnreadable
        }
    }
    @discardableResult
    func persistReadings() -> Bool {
        guard !store.isDemo else { return true }
        guard !store.accountsReadFailed, !store.readingCacheMigrationBlocked else { return false }
        // A missing configuration is not an explicit deletion of its cached readings.
        guard !accountsFileMissing else { return true }
        guard store.hasReadingCache || !store.readingCache.isEmpty else { return true }
        let signatures = Dictionary(store.accounts.map { ($0.id, AccountEmail.sourceSignature($0)) }, uniquingKeysWith: { first, _ in first })
        store.readingCache = store.readingCache.filter { signatures[$0.key] == $0.value.sourceSignature }
        var cache: [String: ReadingCache] = [:]
        for (id, var record) in store.readingCache {
            record.reading?.resetHistory = nil
            cache[id.uuidString] = record
        }
        do {
            try store.persistence.save(cache, to: ReadingCache.file)
            store.hasReadingCache = true
            store.clearIssue(.readingCacheWriteFailed)
            return true
        } catch {
            if !store.issues.contains(where: { $0.key == .readingCacheUnreadable }) {
                store.setIssue(.readingCacheWriteFailed, "最新读数未能缓存到本机。")
            }
            return false
        }
    }

}

private struct RecoverableAccounts: Codable {
    var values: [AccountConfig] = []
    var hadInvalidEntries = false
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        guard (container.count ?? 0) <= 1_000 else { throw ProviderError.invalidData }
        while !container.isAtEnd {
            let entry = try container.superDecoder()
            if let account = try? AccountConfig(from: entry) { values.append(account) }
            else { hadInvalidEntries = true }
        }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        for account in values { try container.encode(account) }
    }
}
