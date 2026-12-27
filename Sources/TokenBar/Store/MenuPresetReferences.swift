import Foundation

/// Preserve existing on-disk references across local account rediscovery.
/// The legacy prefix is a storage detail. These values never enter sync.
@MainActor
enum MenuPresetReferences {
    private static let referencePrefix = "cloud-metric:"

    private struct Reference: Codable, Hashable {
        var accountKey: String
        var suffix: String
    }

    // The fallback UUID keeps a removed account's local selection stable until it returns.
    private struct StoredReference: Codable {
        var accountKey: String
        var suffix: String
        var localAccountID: UUID?
        var portable: Reference { Reference(accountKey: accountKey, suffix: suffix) }
    }

    static func resolvedSelection(_ selection: [String], store: AppStore) -> Set<String> {
        guard selection.contains(where: { $0.hasPrefix(referencePrefix) }) else { return Set(selection) }
        let byKey = accountIDs(store: store)
        return Set(selection.map { value in
            guard let reference = reference(value), let id = byKey[reference.accountKey] ?? reference.localAccountID else { return value }
            return id.uuidString + reference.suffix
        })
    }

    /// A first sign-in can carry this Mac's own layout into a new owner
    /// profile. Only the already verified account mappings may change keys.
    static func remapped(_ selection: [String], using mapping: [String: String], store: AppStore) -> [String] {
        let current = accountIDs(store: store)
        return Set(selection.map { value in
            guard var item = reference(value) else { return value }
            item.accountKey = mapping[item.accountKey] ?? item.accountKey
            item.localAccountID = current[item.accountKey]
            return stored(item) ?? value
        }).sorted()
    }

    static func retainedSelection(_ selection: [String], store: AppStore) -> [String] {
        let byID = accountKeys(store: store)
        let byKey = accountIDs(store: store)
        return Set(selection.map { value in
            if var reference = reference(value) {
                reference.localAccountID = byKey[reference.accountKey] ?? reference.localAccountID
                return stored(reference) ?? value
            }
            guard value.count > 36, let id = UUID(uuidString: String(value.prefix(36))), let key = byID[id] else { return value }
            let suffix = String(value.dropFirst(36))
            let reference = StoredReference(accountKey: key, suffix: suffix, localAccountID: id)
            guard valid(reference.portable) else { return value }
            return stored(reference) ?? value
        }).sorted()
    }

    private static func accountKeys(store: AppStore) -> [UUID: String] {
        var keys: [UUID: String] = [:]
        for value in store.menuPresets.flatMap(\.selection) {
            if let reference = reference(value), let id = reference.localAccountID { keys[id] = reference.accountKey }
        }
        for account in store.accounts { keys[account.id] = store.storeCloudSync.cloudKey(account) }
        return keys
    }

    private static func accountIDs(store: AppStore) -> [String: UUID] {
        var ids: [String: UUID] = [:]
        for value in store.menuPresets.flatMap(\.selection) {
            if let reference = reference(value), let id = reference.localAccountID { ids[reference.accountKey] = id }
        }
        let current = Dictionary(store.accounts.map { (store.storeCloudSync.cloudKey($0), $0.id) }, uniquingKeysWith: { first, _ in first })
        ids.merge(current) { _, current in current }
        return ids
    }

    private static func stored(_ reference: StoredReference) -> String? {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(reference) else { return nil }
        let value = referencePrefix + data.base64EncodedString()
        return value.utf8.count <= 8_192 ? value : nil
    }

    private static func reference(_ value: String) -> StoredReference? {
        guard value.hasPrefix(referencePrefix), value.utf8.count <= 8_192,
              let data = Data(base64Encoded: String(value.dropFirst(referencePrefix.count))),
              let reference = try? JSONDecoder().decode(StoredReference.self, from: data), valid(reference.portable) else { return nil }
        return reference
    }

    private static func valid(_ reference: Reference) -> Bool {
        !reference.accountKey.isEmpty && reference.accountKey.utf8.count <= 1_024 &&
            reference.suffix.utf8.count <= 4_096 && (reference.suffix == "#credits" || reference.suffix.hasPrefix("/"))
    }
}
