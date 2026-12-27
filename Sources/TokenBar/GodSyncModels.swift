import Foundation

enum SyncJSON: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([SyncJSON]), object([String: SyncJSON])
    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        if box.decodeNil() { self = .null }
        else if let value = try? box.decode(Bool.self) { self = .bool(value) }
        else if let value = try? box.decode(Double.self), value.isFinite { self = .number(value) }
        else if let value = try? box.decode(String.self) { self = .string(value) }
        else if let value = try? box.decode([SyncJSON].self) { self = .array(value) }
        else { self = .object(try box.decode([String: SyncJSON].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .null: try box.encodeNil()
        case .bool(let value): try box.encode(value)
        case .number(let value): try box.encode(value)
        case .string(let value): try box.encode(value)
        case .array(let value): try box.encode(value)
        case .object(let value): try box.encode(value)
        }
    }
    var object: [String: SyncJSON]? { if case .object(let value) = self { return value }; return nil }
    var array: [SyncJSON]? { if case .array(let value) = self { return value }; return nil }
    var string: String? { if case .string(let value) = self { return value }; return nil }
    var bool: Bool? { if case .bool(let value) = self { return value }; return nil }
    var number: Double? { if case .number(let value) = self { return value }; return nil }
    subscript(_ key: String) -> SyncJSON? { object?[key] }
    static func encode<T: Encodable>(_ value: T) throws -> SyncJSON {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        return try JSONDecoder().decode(SyncJSON.self, from: encoder.encode(value))
    }
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(type, from: JSONEncoder().encode(self))
    }
}

struct GodSyncDocument: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var revision = 0
    var updatedAt: String?
    var records: [String: SyncJSON] = [:]
    // Older versions sent both the named combinations and the live selection.
    // Drop the exact pair only. Prefix and notification preferences still sync.
    static let localMenuKeys: Set<String> = ["s:menuPresets", "s:menuQuotaSelection"]
    static func sharedRecords(_ records: [String: SyncJSON]) -> [String: SyncJSON] {
        guard localMenuKeys.contains(where: { records[$0] != nil }) else { return records }
        return records.filter { !localMenuKeys.contains($0.key) }
    }
    var shared: Self {
        var copy = self
        copy.records = Self.sharedRecords(records)
        return copy
    }
    func validate() throws {
        guard schemaVersion == 1, revision >= 0, records.count <= 5000,
              records.allSatisfy({ key, value in
                  (key.hasPrefix("a:") || key.hasPrefix("h:") || key.hasPrefix("p:") || key.hasPrefix("s:")) && key.count <= 256 &&
                    (value == .null || value.object != nil)
              }) else { throw GodError.invalidResponse }
    }

    static func conflictState(_ data: Data, newerThan revision: Int) -> GodSyncDocument? {
        struct Conflict: Decodable {
            let error: String
            let state: GodSyncDocument
        }
        guard let conflict = try? JSONDecoder().decode(Conflict.self, from: data),
              conflict.error == "conflict", conflict.state.revision > revision,
              (try? conflict.state.validate()) != nil else { return nil }
        return conflict.state.shared
    }
}
struct GodSyncOperation: Codable, Equatable { var key: String; var value: SyncJSON }
struct GodSyncPatch: Codable { var baseRevision: Int; var operations: [GodSyncOperation] }

/// Persisted queue of only locally changed records. A 409 rebases this queue
/// onto the latest revision, never uploading an entire stale device snapshot.
struct GodSyncJournal: Codable, Equatable, Sendable {
    var remote = GodSyncDocument()
    var baseline: [String: SyncJSON] = [:]
    var pending: [String: SyncJSON] = [:]
    var initialized = false
    var enabledEdits: Set<String> = []

    init(remote: GodSyncDocument = GodSyncDocument(), baseline: [String: SyncJSON] = [:],
         pending: [String: SyncJSON] = [:], initialized: Bool = false, enabledEdits: Set<String> = []) {
        self.remote = remote; self.baseline = baseline; self.pending = pending
        self.initialized = initialized; self.enabledEdits = enabledEdits
    }
    private enum CodingKeys: String, CodingKey { case remote, baseline, pending, initialized, enabledEdits }
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        remote = try box.decode(GodSyncDocument.self, forKey: .remote)
        baseline = try box.decode([String: SyncJSON].self, forKey: .baseline)
        pending = try box.decode([String: SyncJSON].self, forKey: .pending)
        initialized = try box.decode(Bool.self, forKey: .initialized)
        // Older queues had no field intent. Preserve switches that differ from
        // their saved remote, rather than treating every reading as a switch edit.
        enabledEdits = try box.decodeIfPresent(Set<String>.self, forKey: .enabledEdits) ?? Set(pending.compactMap { key, value in
            guard key.hasPrefix("a:"), let enabled = value["enabled"]?.bool,
                  let previous = Self.enabledValue(in: remote.records, key: key)?.bool, enabled != previous else { return nil }
            return key
        })
    }

    mutating func discardSwitchEdits() {
        pending = pending.filter { !$0.key.hasPrefix("s:") }
        enabledEdits.removeAll()
        for (key, value) in pending where key.hasPrefix("a:") {
            pending[key] = accountSwitchPolicy(value, key: key, switches: false)
        }
    }

    @discardableResult
    mutating func discardLocalMenuRecords() -> Bool {
        var changed = false
        for key in GodSyncDocument.localMenuKeys {
            if pending[key] != nil { pending.removeValue(forKey: key); changed = true }
            if baseline[key] != nil { baseline.removeValue(forKey: key); changed = true }
            if remote.records[key] != nil { remote.records.removeValue(forKey: key); changed = true }
            if enabledEdits.contains(key) { enabledEdits.remove(key); changed = true }
        }
        return changed
    }

    private func accountSwitchPolicy(_ value: SyncJSON, key: String, switches: Bool) -> SyncJSON {
        guard key.hasPrefix("a:"), var fields = value.object else { return value }
        if !switches || !enabledEdits.contains(key) {
            if let remoteEnabled = Self.enabledValue(in: remote.records, key: key) { fields["enabled"] = remoteEnabled }
            else if !switches { fields.removeValue(forKey: "enabled") }
        }
        return .object(fields)
    }

    private static func enabledValue(in records: [String: SyncJSON], key: String) -> SyncJSON? {
        records[key]?["enabled"] ?? records["s:enabledAccounts"]?["value"]?[String(key.dropFirst(2))]
    }

    private static func withoutCheckedAt(_ value: SyncJSON) -> SyncJSON {
        guard var account = value.object, var reading = account["reading"]?.object else { return value }
        reading.removeValue(forKey: "checkedAt")
        account["reading"] = .object(reading)
        return .object(account)
    }

    mutating func forgetMissingLocalBindings() {
        // Keep all explicitly queued edits, including intentional removals.
        baseline = baseline.filter { !$0.key.hasPrefix("a:local:") }
    }

    mutating func capture(_ input: [String: SyncJSON], switches: Bool) {
        discardLocalMenuRecords()
        guard initialized else { return }
        let values = GodSyncDocument.sharedRecords(input)
        for (key, value) in values where switches || !key.hasPrefix("s:") {
            if baseline[key] != value {
                // Polling a cached upstream reading advances checkedAt without
                // changing any observed quota, identity, or account switch.
                if key.hasPrefix("a:"), let previous = baseline[key],
                   Self.withoutCheckedAt(previous) == Self.withoutCheckedAt(value) {
                    continue
                }
                if switches, key.hasPrefix("a:"), let enabled = value["enabled"]?.bool,
                   let previous = Self.enabledValue(in: baseline, key: key)?.bool, enabled != previous {
                    if Self.enabledValue(in: remote.records, key: key)?.bool == enabled { enabledEdits.remove(key) }
                    else { enabledEdits.insert(key) }
                }
                pending[key] = accountSwitchPolicy(value, key: key, switches: switches)
            }
        }
        // Removing a local connection is a data edit. God catalog visibility
        // lives in the optional switch records, not account/history deletion.
        for key in baseline.keys where values[key] == nil && key.hasPrefix("a:local:") { pending[key] = .null }
        baseline = values
        if !switches { discardSwitchEdits() }
    }
    private static func observationTime(_ reading: SyncJSON?) -> Double? {
        guard let success = reading?["lastSuccessAt"]?.number else { return nil }
        if let source = reading?["sourceCollectedAt"]?.number { return min(source, success) }
        return reading?["sourceCollectedAtPresent"]?.bool == true ? nil : success
    }

    mutating func rebase(_ document: GodSyncDocument, switches: Bool) {
        remote = document.shared
        discardLocalMenuRecords()
        if !switches { discardSwitchEdits() }
        for (key, value) in pending where key.hasPrefix("a:") {
            guard var local = accountSwitchPolicy(value, key: key, switches: switches).object else { continue }
            if let latest = document.records[key], let oldAt = Self.observationTime(local["reading"]),
               let newAt = Self.observationTime(latest["reading"]), newAt > oldAt {
                local["reading"] = latest["reading"]
            }
            pending[key] = .object(local)
        }
        for (key, value) in pending where key.hasPrefix("h:") {
            let accountKey = "a:" + String(key.dropFirst(2))
            if let account = pending[accountKey] ?? document.records[accountKey], let raw = account["reading"],
               let reading = try? GodSyncProjection.decodeReading(raw), let currentEpoch = GodSyncProjection.epoch(reading),
               let oldEpoch = value["epoch"]?.string, currentEpoch != oldEpoch {
                pending.removeValue(forKey: key); continue
            }
            if let old = document.records[key] { pending[key] = Self.mergeHistory(local: value, remote: old) }
        }
    }
    /// A lost response may have committed some or all of a previous attempt.
    /// Only the authoritative readback can retire those exact pending values.
    mutating func reconcileConfirmedRecords(switches: Bool) {
        for (key, value) in pending {
            let allowed = accountSwitchPolicy(value, key: key, switches: switches)
            guard remote.records[key] == Self.sanitizedPendingValue(allowed, key: key) else { continue }
            pending.removeValue(forKey: key)
            enabledEdits.remove(key)
        }
    }

    func patch(switches: Bool = true, targetBytes: Int = 32 * 1024) -> GodSyncPatch {
        // Large archives must not keep a user's switch or menu edit waiting.
        // Never split a record, including a history exceeding the soft target.
        let eligible = pending.keys.filter {
            !GodSyncDocument.localMenuKeys.contains($0) && (switches || !$0.hasPrefix("s:"))
        }.sorted()
        let settings = eligible.filter { $0.hasPrefix("p:") || $0.hasPrefix("s:") }
        let records = eligible.filter { $0.hasPrefix("a:") || $0.hasPrefix("h:") }
        let encoder = JSONEncoder()
        var bytes = 64 // envelope and maximum decimal revision
        var operations: [GodSyncOperation] = []
        for key in (settings + records).prefix(200) {
            guard let pendingValue = pending[key] else { continue }
            let value = accountSwitchPolicy(pendingValue, key: key, switches: switches)
            let operation = GodSyncOperation(key: key, value: Self.sanitizedPendingValue(value, key: key))
            let length = (try? encoder.encode(operation).count) ?? targetBytes
            if !operations.isEmpty && operations.count >= settings.count && bytes + length > targetBytes { break }
            operations.append(operation)
            bytes += length + 1
        }
        return GodSyncPatch(baseRevision: remote.revision, operations: operations)
    }
    private static func sanitizedPendingValue(_ value: SyncJSON, key: String) -> SyncJSON {
        guard key.hasPrefix("a:"), var record = value.object, var reading = record["reading"]?.object else { return value }
        for field in GodSyncProjection.disallowedReadingFields { reading.removeValue(forKey: field) }
        record["reading"] = .object(reading)
        return .object(record)
    }
    @discardableResult
    mutating func acknowledge(_ patch: GodSyncPatch, document: GodSyncDocument) -> Bool {
        // The server returns the committed document even for a no-op. A 200
        // without the submitted values must leave the entire batch retryable.
        guard document.revision >= patch.baseRevision,
              patch.operations.allSatisfy({ document.records[$0.key] == $0.value }) else { return false }
        remote = document.shared
        discardLocalMenuRecords()
        for operation in patch.operations {
            guard let current = pending[operation.key],
                  Self.sanitizedPendingValue(current, key: operation.key) == operation.value else { continue }
            pending.removeValue(forKey: operation.key); enabledEdits.remove(operation.key)
        }
        return true
    }
    static func mergeHistory(local: SyncJSON, remote: SyncJSON) -> SyncJSON {
        guard var own = local.object, let other = remote.object,
              own["kind"] == .string("history"), other["kind"] == .string("history"),
              own["epoch"] == other["epoch"], own["emailDigest"] == other["emailDigest"],
              let a = own["events"]?.array, let b = other["events"]?.array else { return local }
        var unique: [String: SyncJSON] = [:]
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        for item in b + a {
            let identity = SyncJSON.array([item["id"] ?? .null, item["group"] ?? .null, item["model"] ?? .null, item["resetsAt"] ?? .null])
            if let bytes = try? encoder.encode(identity) { unique[bytes.base64EncodedString()] = item }
        }
        own["events"] = .array(unique.values.sorted {
            let first = $0["resetsAt"]?.number ?? 0, second = $1["resetsAt"]?.number ?? 0
            if first != second { return first < second }
            let a = [$0["id"]?.string ?? "", $0["group"]?.string ?? "", $0["model"]?.string ?? ""].joined(separator: "\n")
            let b = [$1["id"]?.string ?? "", $1["group"]?.string ?? "", $1["model"]?.string ?? ""].joined(separator: "\n")
            return a < b
        })
        return .object(own)
    }
}

enum GodSyncProjection {
    static let disallowedReadingFields = [
        "name", "detail", "resetHistory",
        "product", "displayOrder", "category", "unsubscribed",
        "widgetPriority", "calendarEligible", "renewal",
        "usageMetrics", "reportedResetCards", "codexUsageStage"
    ]

    static func reading(_ reading: AccountReading) throws -> SyncJSON {
        // Trends are fetched from the authoritative source on each device.
        // Do not expand the deployed strict sync schema or repeatedly upload history.
        var portable = reading
        portable.usageMetrics = nil
        portable.reportedResetCards = nil
        portable.resetCards = portable.resetCards.map { ResetCard(status: $0.status, expiresAt: $0.expiresAt) }
        if ["no_usage_data", "unsupported_client"].contains(portable.reason) { portable.reason = nil }
        portable.windows = portable.windows.map { window in
            var window = window; window.usageTrend = nil; return window
        }
        var object = try SyncJSON.encode(portable).object!
        for field in disallowedReadingFields { object.removeValue(forKey: field) }
        return .object(object)
    }
    static func decodeReading(_ value: SyncJSON) throws -> AccountReading {
        guard var object = value.object else { throw GodError.invalidResponse }
        object["detail"] = .string("")
        if object["windows"] == nil { object["windows"] = .array([]) }
        if object["unlimitedCredits"] == nil { object["unlimitedCredits"] = .bool(false) }
        if object["resetCards"] == nil { object["resetCards"] = .array([]) }
        return try SyncJSON.object(object).decode(AccountReading.self)
    }
    static func record(account: AccountConfig, key: String, reading: AccountReading?) throws -> SyncJSON {
        var value: [String: SyncJSON] = ["kind": .string("account"), "accountID": .string(key),
            "source": .string(key.hasPrefix("god:") ? "god" : "local"), "provider": .string(account.provider.rawValue), "serviceLabel": .string(account.displayService)]
        if !account.sourceAccountID.isEmpty { value["sourceAccountID"] = .string(account.sourceAccountID) }
        value["displayOrder"] = try SyncJSON.encode(account.accountDisplayOrder)
        if let reading { value["reading"] = try Self.reading(reading) }
        return .object(value)
    }
    static func epoch(_ reading: AccountReading?) -> String? {
        if let epoch = reading?.resetHistoryIdentity { return epoch }
        guard let key = reading?.identityKey, let identity = AccountIdentity.historyDigest(for: key) else { return nil }
        let hex = Array(identity.prefix(32)); let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
        return groups.map { String(hex[$0]) }.joined(separator: "-")
    }
    static func portableAccount(_ record: SyncJSON) throws -> SyncJSON {
        guard let key = record["accountID"]?.string, let raw = record["reading"], raw != .null else { throw GodError.invalidResponse }
        let reading = try decodeReading(raw)
        var result: [String: SyncJSON] = ["id": .string(key), "status": .string("stale"),
            "profile": .object(["email": reading.email.map(SyncJSON.string) ?? .null]),
            "subscription": .object(["planName": reading.planName.map(SyncJSON.string) ?? .null,
                                      "planMultiplier": reading.planMultiplier.map { .number(Double($0)) } ?? .null]),
            "identity": .object(["provider": .string("synced"), "accountID": .string(key)]),
            "windows": .array(try reading.windows.map { window in
                var value = try SyncJSON.encode(window).object!; value["quotaGroup"] = value.removeValue(forKey: "group"); return .object(value)
            })]
        if let service = record["serviceLabel"] { result["serviceLabel"] = service }
        if let displayOrder = record["displayOrder"] { result["displayOrder"] = displayOrder }
        result["checkedAt"] = .number(reading.checkedAt.timeIntervalSince1970)
        result["lastSuccessAt"] = reading.lastSuccessAt.map { .number($0.timeIntervalSince1970) } ?? .null
        if let source = reading.sourceCollectedAt {
            result["sourceCollectedAt"] = .number(source.timeIntervalSince1970)
        } else if reading.sourceCollectedAtPresent == true {
            result["sourceCollectedAt"] = .null
        }
        if let epoch = reading.resetHistoryIdentity { result["resetHistoryIdentity"] = .string(epoch) }
        result["credits"] = .object(["remaining": reading.credits.map(SyncJSON.number) ?? .null, "unlimited": .bool(reading.unlimitedCredits)])
        if let count = reading.resetCardsAvailable {
            result["resetCredits"] = .object(["available": .number(Double(count)), "cards": try SyncJSON.encode(reading.resetCards)])
        }
        return .object(result)
    }
}
