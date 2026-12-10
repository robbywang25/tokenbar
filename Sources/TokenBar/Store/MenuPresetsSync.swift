import Foundation

/// Portable metric references survive devices with different account UUIDs.
@MainActor
enum MenuPresetsSync {
    private static let referencePrefix = "cloud-metric:"
    private static let maximumBytes = 1_048_576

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

    private enum Metric: Codable, Hashable {
        case raw(String), reference(Reference)
        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if let raw = try? box.decode(String.self) { self = .raw(raw) }
            else { self = .reference(try box.decode(Reference.self)) }
        }
        var sortKey: String {
            switch self {
            case .raw(let value): return "raw:" + value
            case .reference(let value): return "reference:" + value.accountKey + "\0" + value.suffix
            }
        }
        func encode(to encoder: Encoder) throws {
            var box = encoder.singleValueContainer()
            switch self {
            case .raw(let value): try box.encode(value)
            case .reference(let value): try box.encode(value)
            }
        }
    }

    private struct PortablePreset: Codable {
        var id: UUID
        var name: String
        var selection: [Metric]
    }

    private struct Payload: Codable {
        var presets: [PortablePreset]
        var activeID: UUID?
    }

    static func encode(store: AppStore) throws -> SyncJSON {
        try store.menuPresetsController.requireReadable()
        let state = MenuPresetState(presets: store.menuPresets, activeID: store.activeMenuPresetID)
        try state.validate()
        let presets = state.presets.map { PortablePreset(id: $0.id, name: $0.name,
                                                         selection: portableSelection($0.selection, store: store)) }
        let payload = Payload(presets: presets, activeID: state.activeID)
        let data = try JSONEncoder().encode(payload)
        guard data.count <= maximumBytes else { throw GodError.invalidResponse }
        return try JSONDecoder().decode(SyncJSON.self, from: data)
    }

    static func apply(_ value: SyncJSON, store: AppStore) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= maximumBytes else { throw GodError.invalidResponse }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let presets = try payload.presets.map { preset in
            MenuPreset(id: preset.id, name: preset.name, selection: try localSelection(preset.selection, store: store, retainReferences: true).sorted())
        }
        let state = MenuPresetState(presets: presets, activeID: payload.activeID)
        try state.validate()
        try store.menuPresetsController.replaceFromSync(state)
    }

    static func encodeMenuSelection(store: AppStore) throws -> SyncJSON {
        let metrics = portableSelection(Array(store.menuBarPresenter.effectiveMenuSelection), store: store)
        let choices = metrics.map { metric -> SyncJSON in
            switch metric {
            case .raw(let raw): return .object(["rawID": .string(raw)])
            case .reference(let reference):
                var fields: [String: SyncJSON] = ["accountID": .string(reference.accountKey),
                    "windowID": .string(reference.suffix == "#credits" ? "" : String(reference.suffix.dropFirst()))]
                if reference.suffix == "#credits" { fields["kind"] = .string("credits") }
                return .object(fields)
            }
        }
        guard choices.count <= 1_950, try JSONEncoder().encode(choices).count <= maximumBytes else { throw GodError.invalidResponse }
        return .array(choices)
    }

    static func decodeMenuSelection(_ choices: [SyncJSON], store: AppStore) throws -> Set<String> {
        guard choices.count <= 1_950, try JSONEncoder().encode(choices).count <= maximumBytes else { throw GodError.invalidResponse }
        // Decode the whole batch before the caller replaces or persists local choices.
        let metrics = try choices.map { choice -> Metric in
            if let raw = choice["rawID"] {
                guard let value = raw.string else { throw GodError.invalidResponse }
                return .raw(value)
            }
            guard let key = choice["accountID"]?.string, let window = choice["windowID"]?.string,
                  choice["kind"] == nil || choice["kind"] == .string("credits") else { throw GodError.invalidResponse }
            let suffix = choice["kind"] == .string("credits") ? "#credits" : "/" + window
            return .reference(Reference(accountKey: key, suffix: suffix))
        }
        return try localSelection(metrics, store: store)
    }

    static func resolvedSelection(_ selection: [String], store: AppStore) -> Set<String> {
        guard selection.contains(where: { $0.hasPrefix(referencePrefix) }) else { return Set(selection) }
        let byKey = accountIDs(store: store)
        return Set(selection.map { value in
            guard let reference = reference(value), let id = byKey[reference.accountKey] ?? reference.localAccountID else { return value }
            return id.uuidString + reference.suffix
        })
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

    private static func portableSelection(_ selection: [String], store: AppStore) -> [Metric] {
        let byID = accountKeys(store: store)
        let portable: [Metric] = selection.map { value in
            if let reference = reference(value) { return .reference(reference.portable) }
            guard value.count > 36, let id = UUID(uuidString: String(value.prefix(36))), let key = byID[id] else { return .raw(value) }
            let suffix = String(value.dropFirst(36))
            guard suffix == "#credits" || suffix.hasPrefix("/") else { return .raw(value) }
            return .reference(Reference(accountKey: key, suffix: suffix))
        }
        return Set(portable).sorted { $0.sortKey < $1.sortKey }
    }

    private static func localSelection(_ selection: [Metric], store: AppStore, retainReferences: Bool = false) throws -> Set<String> {
        guard selection.count <= 1_950 else { throw GodError.invalidResponse }
        let byKey = accountIDs(store: store)
        let local = try Set(selection.map { value in
            switch value {
            case .raw(let raw):
                guard !raw.isEmpty, raw.utf8.count <= 8_192 else { throw GodError.invalidResponse }
                return raw
            case .reference(let reference):
                guard valid(reference) else { throw GodError.invalidResponse }
                let id = byKey[reference.accountKey]
                if !retainReferences, let id { return id.uuidString + reference.suffix }
                guard let opaque = stored(StoredReference(accountKey: reference.accountKey, suffix: reference.suffix, localAccountID: id)) else { throw GodError.invalidResponse }
                return opaque
            }
        })
        return retainReferences ? Set(retainedSelection(Array(local), store: store)) : local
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
