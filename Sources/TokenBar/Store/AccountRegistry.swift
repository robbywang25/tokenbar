import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class AccountRegistry {
    unowned let store: AppStore
    init(store: AppStore) { self.store = store }

    var enabledAccounts: [AccountConfig] { store.orderedAccounts.filter(\.enabled) }
    var disabledAccounts: [AccountConfig] { store.orderedAccounts.filter { !$0.enabled } }
    var hasRefreshableConnections: Bool {
        !store.isDemo && (store.accounts.contains(where: \.enabled) || store.snapshotSources.contains(where: \.discoversAccounts))
    }
    func setAccountEnabled(_ account: AccountConfig, enabled: Bool) {
        guard !store.isStopped, let index = store.accounts.firstIndex(where: { $0.id == account.id }), store.accounts[index].enabled != enabled else { return }
        var updated = store.accounts
        updated[index].enabled = enabled
        do {
            if !store.isDemo { try store.storePersistence.save(updated, name: "accounts.json") }
            store.accounts = updated
            store.revision += 1
            store.now = Date()
            store.publishWidgetSnapshot()
            if enabled {
                let generation = store.profileGeneration
                Task { [weak store] in
                    guard let store, store.profileGeneration == generation else { return }
                    await store.recoverOAuthCredentials(for: [account])
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    await store.refreshScheduler.refresh()
                }
            }
        } catch { store.setIssue(.accountsWriteFailed, "账号改动未能保存到本机。") }
    }
    func accountEmail(_ account: AccountConfig) -> String? {
        guard store.readingCache[account.id]?.sourceSignature == AccountEmail.sourceSignature(account) else { return nil }
        if let email = AccountEmail.validated(store.readingCache[account.id]?.reading?.email) { return email }
        guard let saved = store.readingCache[account.id]?.email,
              saved.sourceSignature == AccountEmail.sourceSignature(account),
              let email = AccountEmail.validated(saved.email) else { return nil }
        if let reading = store.readingCache[account.id]?.reading, saved.conflicts(with: reading) { return nil }
        return email
    }
    func setQuotaSourceAuthorization(_ sourceID: UUID, allowed: Bool) {
        if allowed {
            guard store.blockedQuotaSourceIDs.remove(sourceID) != nil else { return }
        } else {
            guard store.blockedQuotaSourceIDs.insert(sourceID).inserted else { return }
        }
        store.quotaSourceAuthorizationRevisions[sourceID, default: 0] += 1
        store.defaults.set(store.blockedQuotaSourceIDs.map(\.uuidString), forKey: "blockedQuotaSourceIDs.v1")
        if !allowed { quarantineBlockedQuotaReadings(); store.publishWidgetSnapshot() }
    }
    func quarantineBlockedQuotaReadings() {
        guard !store.blockedQuotaSourceIDs.isEmpty else { return }
        for account in store.accounts where account.snapshotSourceID.map(store.blockedQuotaSourceIDs.contains) == true {
            store.setReading(AccountReading(status: .needsAuth, checkedAt: Date(), lastSuccessAt: nil,
                detail: "额度授权暂不可用，等待重新验证。", reason: "needs_auth"), for: account)
            store.readingCache[account.id]?.menu = nil
        }
        store.storePersistence.persistReadings()
    }
    func accountIdentityLabel(_ account: AccountConfig) -> String {
        accountEmail(account) ?? "邮箱待确认"
    }
    func accountIdentityHelp(_ account: AccountConfig) -> String {
        guard let email = accountEmail(account) else { return "来源尚未提供邮箱。" }
        return AccountEmail.validated(store.readingCache[account.id]?.reading?.email) != nil
            ? email : email + "\n上次识别的邮箱；当前来源未返回邮箱。"
    }
    func rememberAccountEmails() {
        for account in store.accounts {
            let id = account.id
            guard store.readingCache[id]?.sourceSignature == AccountEmail.sourceSignature(account) else {
                store.readingCache.removeValue(forKey: id)
                continue
            }
            guard let reading = store.readingCache[id]?.reading else { continue }
            if let email = AccountEmail.validated(reading.email) {
                store.readingCache[id]?.email = RememberedAccountEmail(email: email,
                    sourceSignature: AccountEmail.sourceSignature(account), identityKey: reading.identityKey,
                    resetHistoryIdentity: reading.resetHistoryIdentity)
            } else if reading.status == .connected || reading.reason == "invalid_data" || reading.reason == "duplicate" ||
                        reading.email != nil || store.readingCache[id]?.email?.conflicts(with: reading) == true {
                store.readingCache[id]?.email = nil
            }
        }
    }
    func connectSnapshotSource(_ config: AccountConfig, secret: String? = nil) async throws {
        let store = self.store
        guard !store.isDemo else { throw CancellationError() }
        try store.storePersistence.requireWritableAccounts()
        guard !store.isStopped else { throw CancellationError() }
        guard !store.connecting, !store.snapshotSourcesReadFailed, store.snapshotSources.count < 30,
              config.provider == .snapshot,
              !store.accounts.contains(where: { $0.id == config.id }),
              [.snapshotFile, .snapshotURL, .snapshotSSH].contains(config.method),
              !config.name.isEmpty, config.name.count <= 80, config.location.count <= 4096,
              !store.snapshotSources.contains(where: { $0.id == config.id ||
                  ($0.connection.method == config.method && config.method != .snapshotURL &&
                   SnapshotSource.locationKey($0.connection) == SnapshotSource.locationKey(config)) }) else {
            throw ProviderError.invalidConfiguration
        }
        let generation = store.profileGeneration
        store.connecting = true
        defer { if store.profileGeneration == generation { store.connecting = false } }
        var savedSecret = false
        if let secret, !secret.isEmpty {
            guard config.method == .snapshotURL, secret.count <= 16384,
                  !secret.contains("\n"), !secret.contains("\r") else { throw ProviderError.invalidConfiguration }
            try CredentialStore.save(Data(secret.utf8), account: config.id.uuidString)
            savedSecret = true
        }
        do {
            _ = try await store.client.fetchCatalog(config)
            guard !store.isStopped, store.profileGeneration == generation else { throw CancellationError() }
            let updated = store.snapshotSources + [SnapshotSource(connection: config)]
            try store.storePersistence.save(updated, name: "snapshot-sources.json")
            store.snapshotSources = updated
            store.revision += 1
            store.onSavedStateChange?()
            await store.refreshScheduler.refresh()
        } catch {
            if savedSecret { CredentialStore.delete(account: config.id.uuidString) }
            throw error
        }
    }
    func setAccountDiscovery(_ id: UUID, enabled: Bool) {
        guard !store.isDemo, !store.accountsReadFailed, !store.snapshotSourcesReadFailed,
              let index = store.snapshotSources.firstIndex(where: { $0.id == id }) else { return }
        guard store.snapshotSources[index].discoversAccounts != enabled else { return }
        var updated = store.snapshotSources
        updated[index].discoversAccounts = enabled
        do {
            try store.storePersistence.save(updated, name: "snapshot-sources.json")
            store.snapshotSources = updated
            store.revision += 1
            store.onSavedStateChange?()
        } catch { store.setIssue(.snapshotSourcesWriteFailed, "账号同步设置未能保存。") }
    }
    func restoreExcludedAccounts(_ id: UUID) {
        guard !store.isDemo, !store.accountsReadFailed, !store.snapshotSourcesReadFailed,
              let index = store.snapshotSources.firstIndex(where: { $0.id == id }) else { return }
        var updated = store.snapshotSources
        updated[index].excludedAccountIDs = []
        do {
            try store.storePersistence.save(updated, name: "snapshot-sources.json")
            store.snapshotSources = updated
            store.revision += 1
            let generation = store.profileGeneration
            Task { [weak store] in
                guard let store, store.profileGeneration == generation else { return }
                await store.refreshScheduler.refresh()
            }
        } catch { store.setIssue(.snapshotSourcesWriteFailed, "账号同步设置未能保存。") }
    }
    func disconnectSnapshotSource(_ id: UUID) {
        guard !store.isDemo, !store.accountsReadFailed, !store.snapshotSourcesReadFailed,
              let source = store.snapshotSources.first(where: { $0.id == id }) else { return }
        let updated = store.snapshotSources.filter { $0.id != id }
        do {
            // Stop requests first. A failed account-cache cleanup must never
            // resume a connection the user explicitly disconnected.
            try store.storePersistence.save(updated, name: "snapshot-sources.json")
            store.snapshotSources = updated
            store.revision += 1
            removeSnapshotAccounts(for: id)
            if source.connection.method == .snapshotURL { CredentialStore.delete(account: id.uuidString) }
        } catch { store.setIssue(.snapshotSourcesWriteFailed, "无法保存来源变更，请检查本机存储权限。") }
    }
    private func removeSnapshotAccounts(for sourceID: UUID) {
        let removed = store.accounts.filter { $0.snapshotSourceID == sourceID }
        guard !removed.isEmpty else { return }
        let updated = store.accounts.filter { $0.snapshotSourceID != sourceID }
        do {
            // Persist the entire removal before clearing any dependent state.
            try store.storePersistence.save(updated, name: "accounts.json")
            store.accounts = updated
            store.revision += 1
            for account in removed {
                store.readingCache.removeValue(forKey: account.id)
                store.resetCalendarHistory.removeAccount(account.id)
            }
            store.menuBarPresenter.rememberMenuReadings()
            rememberAccountEmails()
            store.menuBarPresenter.rememberMenuChoices()
            store.storePersistence.persistReadings()
            store.storePersistence.persistResetCalendarHistoryIfNeeded()
            store.publishWidgetSnapshot()
        } catch { store.setIssue(.accountsWriteFailed, "无法保存账号变更，请检查本机存储权限。") }
    }
    @discardableResult
    func reconcileSnapshotAccounts(_ catalogs: [UUID: SnapshotCatalog]) -> Bool {
        guard !store.accountsReadFailed else { return false }
        var updated = store.accounts
        for source in store.snapshotSources {
            // Honor an exclusion even if a previous account-list write failed.
            updated.removeAll { $0.snapshotSourceID == source.id && source.excludedAccountIDs.contains($0.sourceAccountID) }
            guard let catalog = catalogs[source.id] else { continue }
            // Scope slots through owns so legacy file/SSH accounts can still
            // be adopted, and equal slot IDs in other sources stay independent.
            var accountIndices: [String: Int] = [:]
            for index in updated.indices where source.owns(updated[index]) {
                let slotID = updated[index].sourceAccountID
                if accountIndices[slotID] == nil { accountIndices[slotID] = index }
            }
            for entry in catalog.entries where !source.excludedAccountIDs.contains(entry.id) {
                if let index = accountIndices[entry.id] {
                    guard updated[index].enabled else { continue }
                    updated[index].snapshotSourceID = source.id
                    // Service metadata belongs to the subscribed source. Keep
                    // the local account identity and user name while following
                    // channel refinements such as Gemini CLI / Web / API.
                    updated[index].serviceLabel = entry.serviceLabel
                    updated[index].displayOrder = entry.displayOrder
                } else if source.discoversAccounts && entry.shouldDiscover {
                    guard updated.count < 1_000 else { store.setIssue(.accountLimit, "账号数量超过上限，新增账号未能同步。"); return false }
                    var account = source.connection
                    account.id = UUID()
                    account.sourceAccountID = entry.id
                    account.name = entry.serviceLabel
                    account.serviceLabel = entry.serviceLabel
                    account.displayOrder = entry.displayOrder
                    account.snapshotSourceID = source.id
                    accountIndices[entry.id] = updated.count
                    updated.append(account)
                }
            }
        }
        guard updated != store.accounts else { store.clearIssue(.accountLimit); return true }
        store.clearIssue(.accountLimit)
        do {
            try store.storePersistence.save(updated, name: "accounts.json")
            let removed = Set(store.accounts.map(\.id)).subtracting(updated.map(\.id))
            for id in removed { store.readingCache.removeValue(forKey: id); store.resetCalendarHistory.removeAccount(id) }
            store.accounts = updated
            return true
        } catch {
            store.setIssue(.accountsWriteFailed, "新增账号未能保存，稍后会再次同步。")
            return false
        }
    }
    func connect(_ config: AccountConfig, secret: String? = nil) async throws {
        let store = self.store
        guard !store.isDemo else { throw CancellationError() }
        try store.storePersistence.requireWritableAccounts()
        guard !store.isStopped else { throw CancellationError() }
        guard !store.connecting, store.accounts.count < 1_000 else { throw ProviderError.invalidConfiguration }
        let generation = store.profileGeneration
        store.connecting = true
        defer { if store.profileGeneration == generation { store.connecting = false } }
        guard !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              config.name.count <= 80, config.location.count <= 4096,
              !store.accounts.contains(where: { $0.id == config.id || AppStore.sameConfiguredSource($0, config) }) else { throw ProviderError.duplicate }
        var savedSecret = false
        if let secret, !secret.isEmpty {
            guard config.method == .snapshotURL, secret.count <= 16384,
                  !secret.contains("\n"), !secret.contains("\r") else { throw ProviderError.invalidConfiguration }
            try CredentialStore.save(Data(secret.utf8), account: config.id.uuidString)
            savedSecret = true
        }
        do {
            let reading = try await store.client.fetch(config)
            guard !store.isStopped, store.profileGeneration == generation else { throw CancellationError() }
            guard config.provider == .snapshot || reading.status == .connected || reading.status == .stale else {
                throw reading.status == .needsAuth ? ProviderError.needsAuth : ProviderError.unavailable
            }
            if let identity = reading.identityKey, store.readings.values.contains(where: { $0.identityKey == identity }) { throw ProviderError.duplicate }
            var updated = store.accounts; updated.append(config)
            try store.storePersistence.save(updated, name: "accounts.json")
            store.revision += 1
            store.accounts = updated
            store.now = Date()
            store.storePersistence.recordResetHistory(account: config, previous: nil, next: reading)
            store.setReading(reading, for: config)
            store.menuBarPresenter.rememberMenuReadings()
            rememberAccountEmails()
            store.menuBarPresenter.rememberMenuChoices()
            store.clearIssue(.localConnectionFailed)
            store.storePersistence.persistReadings()
            store.storePersistence.persistResetCalendarHistoryIfNeeded()
            store.flushLocalHistory(ifDue: true)
            store.publishWidgetSnapshot()
        } catch {
            if savedSecret { CredentialStore.delete(account: config.id.uuidString) }
            throw error
        }
    }
    @discardableResult
    func remove(_ config: AccountConfig) -> Error? {
        do { try store.storePersistence.requireWritableAccounts() } catch { return error }
        var updated = store.accounts
        updated.removeAll { $0.id == config.id }
        do {
            if !store.isDemo, let sourceID = config.snapshotSourceID,
               let index = store.snapshotSources.firstIndex(where: { $0.id == sourceID }) {
                guard !store.snapshotSourcesReadFailed else { throw ProviderError.invalidConfiguration }
                var sources = store.snapshotSources
                sources[index].excludedAccountIDs.insert(config.sourceAccountID)
                try store.storePersistence.save(sources, name: "snapshot-sources.json")
                store.snapshotSources = sources
            }
            if !store.isDemo { try store.storePersistence.save(updated, name: "accounts.json") }
            store.revision += 1
            store.accounts = updated; store.readingCache.removeValue(forKey: config.id)
            store.menuBarPresenter.rememberMenuReadings()
            rememberAccountEmails()
            store.menuBarPresenter.rememberMenuChoices()
            if !store.isDemo {
                if config.method == .snapshotURL && config.snapshotSourceID == nil { CredentialStore.delete(account: config.id.uuidString) }
                if [.claude, .codex].contains(config.provider), let location = Self.credentialLocation(of: config) {
                    let recoveryKey = OAuthCredentialCoordinator.recoveryAccount(kind: config.provider, location: location)
                    let stillShared = updated.contains { other in
                        other.provider == config.provider &&
                        Self.credentialLocation(of: other).map {
                            OAuthCredentialCoordinator.recoveryAccount(kind: other.provider, location: $0) == recoveryKey
                        } == true
                    }
                    if !stillShared {
                        let keychain = store.client.credentialKeychain
                        Task { await OAuthCredentialCoordinator.shared.removeRecovery(kind: config.provider, location: location, keychain: keychain) }
                    }
                }
                store.removeLocalHistory(for: config.id)
                store.resetCalendarHistory.removeAccount(config.id)
                store.storePersistence.persistReadings()
                store.storePersistence.persistResetCalendarHistoryIfNeeded()
                store.publishWidgetSnapshot()
            }
            return nil
        } catch {
            store.setIssue(.accountsWriteFailed, "无法保存账号变更，请检查本机存储权限。")
            return error
        }
    }

    private static func credentialLocation(of config: AccountConfig) -> CredentialLocation? {
        guard let connection = try? config.connection else { return nil }
        switch connection {
        case .codex(let location), .claude(let location): return location
        default: return nil
        }
    }

    func connectLocalAccounts() async {
        let store = self.store
        guard !store.isDemo else { return }
        let generation = store.profileGeneration
        for kind in [ProviderKind.codex, .claude, .grok] {
            guard store.profileGeneration == generation, !store.isStopped else { return }
            if kind == .claude && !FileManager.default.fileExists(atPath: kind.defaultPath) {
                let service = "Claude Code-credentials"
                guard !store.accounts.contains(where: { $0.provider == .claude && $0.method == .keychain && $0.location == service }),
                      (try? store.client.credentialReader(service, nil)) != nil else { continue }
                let config = AccountConfig(provider: .claude, name: kind.title, method: .keychain, location: service)
                do { try await connect(config) }
                catch {
                    guard store.profileGeneration == generation else { return }
                    store.setIssue(.localConnectionFailed, "\(kind.title)：\((error as? ProviderError ?? .unavailable).message)")
                }
                continue
            }
            guard FileManager.default.fileExists(atPath: kind.defaultPath), !store.accounts.contains(where: { $0.provider == kind && $0.location == kind.defaultPath }) else { continue }
            let config = AccountConfig(provider: kind, name: kind.title, method: kind == .grok ? .grokCLI : .localFile, location: kind.defaultPath)
            do { try await connect(config) }
            catch {
                guard store.profileGeneration == generation else { return }
                store.setIssue(.localConnectionFailed, "\(kind.title)：\((error as? ProviderError ?? .unavailable).message)") }
        }
        guard store.profileGeneration == generation, !store.isStopped else { return }
        await store.refreshScheduler.refresh()
    }

}
