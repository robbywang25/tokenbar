import CryptoKit
import Foundation
import TokenBarWidgetShared

struct NoticePreferences: Codable, Equatable {
    var enabled = true
    var useBeforeReset = true
    var lowBalance = false
    var newCycle = false
    var resetCardExpiry = false
    var needsLogin = false
    var quietStart = 22
    var quietEnd = 8
    var resetHours = 24
    var resetMinimumPercent = 20

    static let resetHourOptions = [1, 2, 6, 12, 24]
    static let resetMinimumPercentRange = 10...80

    enum CodingKeys: String, CodingKey {
        case enabled, useBeforeReset, lowBalance, newCycle, resetCardExpiry, needsLogin, quietStart, quietEnd
        case resetHours, resetMinimumPercent
    }

    func normalized() -> Self {
        var result = self
        if !(0...23).contains(quietStart) { result.quietStart = 22 }
        if !(0...23).contains(quietEnd) { result.quietEnd = 8 }
        if !Self.resetHourOptions.contains(resetHours) { result.resetHours = 24 }
        if !Self.resetMinimumPercentRange.contains(resetMinimumPercent) || resetMinimumPercent % 10 != 0 {
            result.resetMinimumPercent = 20
        }
        return result
    }

    func isQuiet(at now: Date, timeZone: TimeZone) -> Bool {
        QuotaInsightPreferences(quietStart: quietStart, quietEnd: quietEnd).isQuiet(at: now, timeZone: timeZone)
    }

    func allows(_ kind: NoticeKind) -> Bool {
        switch kind {
        case .useBeforeReset: return useBeforeReset
        case .lowBalance: return lowBalance
        case .newCycle: return newCycle
        case .resetCardExpiry: return resetCardExpiry
        case .needsLogin: return needsLogin
        }
    }
}

extension NoticePreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        useBeforeReset = try values.decode(Bool.self, forKey: .useBeforeReset)
        lowBalance = try values.decode(Bool.self, forKey: .lowBalance)
        newCycle = try values.decode(Bool.self, forKey: .newCycle)
        resetCardExpiry = try values.decode(Bool.self, forKey: .resetCardExpiry)
        needsLogin = try values.decode(Bool.self, forKey: .needsLogin)
        quietStart = try values.decode(Int.self, forKey: .quietStart)
        quietEnd = try values.decode(Int.self, forKey: .quietEnd)
        // Additive fields preserve every existing switch and quiet hour on upgrade.
        resetHours = try values.decodeIfPresent(Int.self, forKey: .resetHours) ?? 24
        resetMinimumPercent = try values.decodeIfPresent(Int.self, forKey: .resetMinimumPercent) ?? 20
    }
}

enum NoticeKind: String, Codable {
    case useBeforeReset, lowBalance, newCycle, resetCardExpiry, needsLogin
    init(_ kind: QuotaInsightEvent.Kind) {
        switch kind {
        case .low: self = .lowBalance
        case .reset: self = .newCycle
        case .expiry: self = .resetCardExpiry
        case .authentication: self = .needsLogin
        }
    }
}

struct MenuBarNotice: Equatable {
    let title: String
    let message: String
    let kind: NoticeKind
    let expiry: ExpiryNotice?
}

/// The inbox keeps observations; this center alone owns delivery receipts.
final class NoticeCenter {
    struct Receipt: Codable, Equatable {
        let key: String
        let retainUntil: Date
    }
    private struct LegacyExpiryReceipt: Decodable {
        let id: String
        let resetsAt: Date
    }
    private struct Candidate {
        let key: String
        let cycle: Date
        let notice: MenuBarNotice
    }
    static let preferencesKey = "menuBarNoticePreferences.v1"
    static let receiptFile = PersistenceFile<[Receipt]>(name: "notice-receipts.json", maximumBytes: 1_048_576, validate: { receipts in
        guard receipts.count <= 4096, Set(receipts.map(\.key)).count == receipts.count,
              receipts.allSatisfy({ $0.key.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil && ResetCalendarInstant.isValid($0.retainUntil) }) else { throw PersistenceError.invalidFile }
    })
    private let persistence: PersistenceStore
    private let defaults: PreferenceStore
    private(set) var preferences: NoticePreferences
    private(set) var receipts: [Receipt] = []
    private(set) var readFailed = false
    private(set) var writeFailed = false

    init(persistence: PersistenceStore, defaults: UserDefaults, insightPreferences: QuotaInsightPreferences,
         insightState: QuotaInsightState, demo: Bool = false) {
        self.persistence = persistence
        self.defaults = PreferenceStore(defaults)
        if demo { preferences = NoticePreferences(); return }
        preferences = Self.loadPreferences(defaults, legacy: insightPreferences)
        if defaults.object(forKey: Self.preferencesKey) == nil { updatePreferences(preferences) }
        switch persistence.load(Self.receiptFile) {
        case .loaded(let value): receipts = value
        case .unreadable: readFailed = true
        case .missing: migrateReceipts(insightState: insightState)
        }
    }

    static func loadPreferences(_ defaults: UserDefaults, legacy: QuotaInsightPreferences) -> NoticePreferences {
        if let data = defaults.data(forKey: preferencesKey), data.count <= 65_536,
           let value = try? JSONDecoder().decode(NoticePreferences.self, from: data) { return value.normalized() }
        let expiry = defaults.object(forKey: "expiryAlertsEnabled.v1") == nil ? true : defaults.bool(forKey: "expiryAlertsEnabled.v1")
        return NoticePreferences(enabled: expiry || legacy.passiveNotices, useBeforeReset: expiry,
            lowBalance: legacy.passiveNotices, newCycle: legacy.passiveNotices, resetCardExpiry: legacy.passiveNotices,
            needsLogin: legacy.passiveNotices, quietStart: legacy.quietStart, quietEnd: legacy.quietEnd).normalized()
    }

    func updatePreferences(_ value: NoticePreferences, persist: Bool = true) {
        preferences = value.normalized()
        guard persist else { return }
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.preferencesKey) }
        // Older clients still understand the expiry switch and quiet-hours fields.
        defaults.set(preferences.useBeforeReset, forKey: "expiryAlertsEnabled.v1")
    }

    func reloadPreferences(legacy: QuotaInsightPreferences) {
        preferences = Self.loadPreferences(defaults.defaults, legacy: legacy)
    }

    func allowsDelivery(at now: Date, timeZone: TimeZone) -> Bool {
        preferences.enabled && !preferences.isQuiet(at: now, timeZone: timeZone) && !readFailed
    }

    func takeNext(accounts: [AccountConfig], readings: [UUID: AccountReading], insightState: QuotaInsightState,
                  insightPreferences: QuotaInsightPreferences, now: Date, timeZone: TimeZone,
                  only kind: NoticeKind? = nil, identity: (AccountConfig) -> String) -> MenuBarNotice? {
        guard allowsDelivery(at: now, timeZone: timeZone) else { return nil }
        // Keep live cycles even if an account is temporarily disabled or absent.
        let retained = receipts.filter { $0.retainUntil > now }
        let seen = Set(retained.map(\.key))
        let active = accounts.filter(\.enabled)
        let activeByID = Dictionary(active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var candidates: [Candidate] = []
        for event in insightState.events where preferences.allows(NoticeKind(event.kind)) {
            guard now.timeIntervalSince(event.createdAt) >= -ObservationClock.futureTolerance, now.timeIntervalSince(event.createdAt) <= 60,
                  let account = activeByID[event.accountID], let reading = readings[account.id],
                  insightState.isActionable(event, account: account, reading: reading, preferences: insightPreferences, now: now) else { continue }
            if event.kind == .low, event.threshold == 20 {
                let legacyKey = Self.key(event.accountID, window: event.windowID,
                    cycle: event.deadline ?? Date(timeIntervalSince1970: 0), kind: .lowBalance)
                if seen.contains(legacyKey) { continue }
            }
            let cycle = event.deadline ?? event.createdAt
            let eventKind = NoticeKind(event.kind)
            candidates.append(Candidate(key: Self.key(for: event), cycle: cycle,
                notice: MenuBarNotice(title: identity(account) + " · " + account.displayService,
                    message: event.message(windowLabel: reading.windows.first { $0.id == event.windowID }?.label ?? "额度"), kind: eventKind, expiry: nil)))
        }
        if preferences.useBeforeReset {
            for account in active {
                guard let reading = readings[account.id], reading.isFresh(at: now) else { continue }
                for window in reading.visibleWindows {
                    guard !window.unlimited, window.alert(at: now, resetHours: preferences.resetHours,
                          resetMinimumPercent: preferences.resetMinimumPercent) == "即将重置",
                          let remaining = window.remainingPercent, remaining.isFinite, (0...100).contains(remaining),
                          let reset = window.resetsAt else { continue }
                    let expiry = ExpiryNotice(id: account.id.uuidString + "/" + window.id + "@" + String(reset.timeIntervalSince1970),
                        accountName: identity(account), serviceLabel: account.displayService,
                        windowLabel: window.title + (window.model.map { " · " + $0 } ?? ""), remainingPercent: remaining, resetsAt: reset)
                    let minutes = max(1, Int(ceil(reset.timeIntervalSince(now) / 60)))
                    candidates.append(Candidate(key: Self.key(account.id, window: window.id, cycle: reset, kind: .useBeforeReset), cycle: reset,
                        notice: MenuBarNotice(title: identity(account) + " · " + account.displayService,
                            message: expiry.windowLabel + "剩余 \(remaining.formatted(.number.precision(.fractionLength(0...1))))%，约 \(minutes) 分钟后重置",
                            kind: .useBeforeReset, expiry: expiry)))
                }
            }
        }
        guard retained.count < 4096,
              let candidate = candidates.enumerated().filter({ !seen.contains($0.element.key) && (kind == nil || $0.element.notice.kind == kind) })
                .min(by: { $0.element.cycle == $1.element.cycle ? $0.offset < $1.offset : $0.element.cycle < $1.element.cycle })?.element else { return nil }
        let receipt = Receipt(key: candidate.key, retainUntil: max(candidate.cycle, now).addingTimeInterval(45 * 86_400))
        // A notice is consumed only once the atomic receipt write has succeeded.
        do {
            try persistence.save(retained + [receipt], to: Self.receiptFile)
            receipts = retained + [receipt]; writeFailed = false
            return candidate.notice
        } catch { writeFailed = true; return nil }
    }

    /// Startup observations must not be replayed as fresh passive notices.
    @discardableResult
    func primeExisting(state: QuotaInsightState, now: Date = Date()) -> Bool {
        guard !readFailed else { return false }
        var merged = Dictionary(uniqueKeysWithValues: receipts.filter { $0.retainUntil > now }.map { ($0.key, $0.retainUntil) })
        for event in state.events {
            let cycle = event.deadline ?? event.createdAt
            let key = Self.key(for: event)
            merged[key] = max(merged[key] ?? .distantPast, max(cycle, event.createdAt).addingTimeInterval(45 * 86_400))
        }
        guard merged.count <= 4096 else { writeFailed = true; return false }
        let next = merged.map { Receipt(key: $0.key, retainUntil: $0.value) }.sorted { $0.key < $1.key }
        guard next != receipts else { return true }
        do {
            try persistence.save(next, to: Self.receiptFile)
            receipts = next; writeFailed = false
            return true
        } catch { writeFailed = true; return false }
    }

    private static func key(for event: QuotaInsightEvent) -> String {
        // Unknown quota cycles share a stable sentinel. Login notices instead
        // use their episode time so a later login failure can be reported.
        let cycle = event.deadline ?? (event.kind == .low ? Date(timeIntervalSince1970: 0) : event.createdAt)
        return key(event.accountID, window: event.windowID, cycle: cycle, kind: NoticeKind(event.kind), threshold: event.kind == .low ? event.threshold : nil)
    }

    static func key(_ accountID: UUID, window: String?, cycle: Date, kind: NoticeKind, threshold: Int? = nil) -> String {
        var value: String = accountID.uuidString + "/" + (window ?? "")
        value += "@" + String(cycle.timeIntervalSince1970) + "|" + kind.rawValue
        if let threshold { value += "|" + String(threshold) }
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func migrateReceipts(insightState: QuotaInsightState) {
        var migrated: [String: Date] = [:]
        if let data = defaults.data(forKey: "expiryNoticeReceipts.v1") {
            guard data.count <= 65_536,
                  let old = try? JSONDecoder().decode([LegacyExpiryReceipt].self, from: data), old.count <= 100 else { readFailed = true; return }
            for receipt in old {
                guard let slash = receipt.id.firstIndex(of: "/"), let separator = receipt.id.lastIndex(of: "@"), slash < separator,
                      let account = UUID(uuidString: String(receipt.id[..<slash])), ResetCalendarInstant.isValid(receipt.resetsAt) else { readFailed = true; return }
                let window = String(receipt.id[receipt.id.index(after: slash)..<separator])
                migrated[Self.key(account, window: window, cycle: receipt.resetsAt, kind: .useBeforeReset)] = receipt.resetsAt.addingTimeInterval(45 * 86_400)
            }
        }
        for event in insightState.events where insightState.notified.contains(event.id) {
            let cycle = event.deadline ?? event.createdAt
            migrated[Self.key(for: event)] = max(cycle, event.createdAt).addingTimeInterval(45 * 86_400)
        }
        guard !migrated.isEmpty else { return }
        receipts = migrated.map { Receipt(key: $0.key, retainUntil: $0.value) }.sorted { $0.key < $1.key }
        do { try persistence.save(receipts, to: Self.receiptFile) }
        catch { writeFailed = true; readFailed = true }
    }
}
