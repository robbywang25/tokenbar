import Foundation
import Security
import LocalAuthentication

protocol CredentialKeychain: Sendable {
    func read(service: String, account: String?) throws -> Data
    func update(_ data: Data, replacing original: Data, service: String, account: String?) throws
    func readRecovery(account: String) throws -> Data?
    func saveRecovery(_ data: Data, account: String) throws
    func deleteRecovery(account: String) throws
    func recoveryRecords() throws -> [String: Data]
}

/// Updates only the selected existing item and never grants permission to show UI.
struct SystemCredentialKeychain: CredentialKeychain {
    func read(service: String, account: String?) throws -> Data {
        try CredentialStore.read(service: service, account: account)
    }

    func update(_ data: Data, replacing original: Data, service: String, account: String?) throws {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecReturnData as String: true,
            kSecReturnPersistentRef as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context]
        if let account { query[kSecAttrAccount as String] = account }
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let item = result as? [String: Any], let current = item[kSecValueData as String] as? Data,
              let reference = item[kSecValuePersistentRef as String] as? Data else { throw ProviderError.awaitingClientRefresh }
        guard current.count <= ProviderClient.maximumBytes, data.count <= ProviderClient.maximumBytes else { throw ProviderError.invalidData }
        guard current == original else { throw CredentialWriteError.changed(current) }
        let selected: [String: Any] = [kSecValuePersistentRef as String: reference,
            kSecUseAuthenticationContext as String: context]
        var check = selected
        check[kSecReturnData as String] = true
        var latest: CFTypeRef?
        guard SecItemCopyMatching(check as CFDictionary, &latest) == errSecSuccess,
              let latestData = latest as? Data, latestData.count <= ProviderClient.maximumBytes else { throw ProviderError.awaitingClientRefresh }
        guard latestData == original else { throw CredentialWriteError.changed(latestData) }
        // Security.framework has no compare-and-swap. The official client can
        // still update after this check; our recovery journal retains the grant.
        guard SecItemUpdate(selected as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess else {
            throw ProviderError.awaitingClientRefresh
        }
    }

    func readRecovery(account: String) throws -> Data? {
        var query = recoveryQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              data.count <= OAuthCredentialCoordinator.maximumRecoveryBytes else { throw ProviderError.awaitingClientRefresh }
        return data
    }

    func saveRecovery(_ data: Data, account: String) throws {
        guard data.count <= OAuthCredentialCoordinator.maximumRecoveryBytes else { throw ProviderError.awaitingClientRefresh }
        let query = recoveryQuery(account: account)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ProviderError.awaitingClientRefresh }
        } else if status != errSecSuccess { throw ProviderError.awaitingClientRefresh }
    }

    func deleteRecovery(account: String) throws {
        let status = SecItemDelete(recoveryQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ProviderError.awaitingClientRefresh }
    }

    func recoveryRecords() throws -> [String: Data] {
        var query = recoveryQuery(account: nil)
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let items = result as? [[String: Any]], items.count <= 1_000 else { throw ProviderError.awaitingClientRefresh }
        var records: [String: Data] = [:]
        var total = 0
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String, account.utf8.count <= 128,
                  let data = item[kSecValueData as String] as? Data,
                  data.count <= OAuthCredentialCoordinator.maximumRecoveryBytes else { throw ProviderError.awaitingClientRefresh }
            total += data.count
            guard total <= 32 * 1_024 * 1_024 else { throw ProviderError.awaitingClientRefresh }
            records[account] = data
        }
        return records
    }

    private func recoveryQuery(account: String?) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: OAuthCredentialCoordinator.recoveryService,
            kSecUseAuthenticationContext as String: context]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }
}

enum CredentialStore {
    static let serviceName = "wang.robby.tokenbar.credentials"

    static func read(service: String, account: String? = nil) throws -> Data {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            // Polling must never repeatedly interrupt the user with access prompts.
            kSecUseAuthenticationContext as String: context
        ]
        if let account { query[kSecAttrAccount as String] = account }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return try validatedRead(status: status, result: result)
    }

    static func validatedRead(status: OSStatus, result: CFTypeRef?) throws -> Data {
        guard status == errSecSuccess,
              let data = result as? Data else { throw ProviderError.needsAuth }
        guard data.count <= ProviderClient.maximumBytes else { throw ProviderError.invalidData }
        return data
    }

    static func save(_ data: Data, service: String = serviceName, account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service, kSecAttrAccount as String: account]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ProviderError.needsAuth }
        } else if status != errSecSuccess { throw ProviderError.needsAuth }
    }

    static func delete(service: String = serviceName, account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
    }
}
