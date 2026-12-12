import Foundation
import TokenBarWidgetShared
import CryptoKit

enum QuotaAccountFilter: String, Codable, CaseIterable {
    case all, favorites, attention
    var title: String { self == .all ? "全部" : self == .favorites ? "关注" : "需处理" }
}

struct QuotaInsightPreferences: Codable, Equatable {
    var favorites: Set<UUID> = []
    var filter: QuotaAccountFilter = .all
    var thresholds: [Int] = [20, 10]
    var expiryHours = 24
    var quietStart = 22
    var quietEnd = 8
    var passiveNotices = false
    var codingOnly = false

    enum CodingKeys: String, CodingKey {
        case favorites, filter, thresholds, expiryHours, quietStart, quietEnd, passiveNotices, codingOnly
    }

    func normalized() -> Self {
        var result = self
        result.favorites = Set(favorites.sorted { $0.uuidString < $1.uuidString }.prefix(1000))
        result.thresholds = Array(Set(thresholds.filter { (1...99).contains($0) }).sorted(by: >).prefix(5))
        if result.thresholds.isEmpty { result.thresholds = [20, 10] }
        if ![6, 12, 24, 48].contains(result.expiryHours) { result.expiryHours = 24 }
        if !(0...23).contains(result.quietStart) { result.quietStart = 22 }
        if !(0...23).contains(result.quietEnd) { result.quietEnd = 8 }
        return result
    }

    func isQuiet(at now: Date, timeZone: TimeZone) -> Bool {
        guard quietStart != quietEnd else { return false }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let hour = calendar.component(.hour, from: now)
        return quietStart < quietEnd ? hour >= quietStart && hour < quietEnd : hour >= quietStart || hour < quietEnd
    }
}

extension QuotaInsightPreferences {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        favorites = try container.decodeIfPresent(Set<UUID>.self, forKey: .favorites) ?? []
        filter = try container.decodeIfPresent(QuotaAccountFilter.self, forKey: .filter) ?? .all
        thresholds = try container.decodeIfPresent([Int].self, forKey: .thresholds) ?? [20, 10]
        expiryHours = try container.decodeIfPresent(Int.self, forKey: .expiryHours) ?? 24
        quietStart = try container.decodeIfPresent(Int.self, forKey: .quietStart) ?? 22
        quietEnd = try container.decodeIfPresent(Int.self, forKey: .quietEnd) ?? 8
        passiveNotices = try container.decodeIfPresent(Bool.self, forKey: .passiveNotices) ?? false
        codingOnly = try container.decodeIfPresent(Bool.self, forKey: .codingOnly) ?? false
    }
}

struct QuotaInsightEvent: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case low, reset, expiry, authentication }
    var id: String
    var accountID: UUID
    var identity: String
    var windowID: String?
    var kind: Kind
    var createdAt: Date
    var remaining: Double?
    var threshold: Int?
    var deadline: Date?
}

struct QuotaInsightState: Codable, Equatable {
    private static let observationLimit = 2048
    private static let receiptLimit = 4096
    struct Observation: Codable, Equatable {
        var identity: String
        var status: ReadingStatus
        var resetAt: Date?
        var cycleAt: Date?
    }
    var seen: [String: Date] = [:]
    var previous: [String: Observation] = [:]
    var identities: [UUID: String] = [:]
    var sourceIdentities: [UUID: String] = [:]
    var verifiedEmails: [UUID: String] = [:]
    var events: [QuotaInsightEvent] = []
    var notified: Set<String> = []
    var readAt: Date? = nil

    func validate() throws {
        func hash(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard seen.count <= Self.receiptLimit, previous.count <= Self.observationLimit, events.count <= 100, notified.count <= 100,
              identities.count <= 1000, sourceIdentities.count <= 1000, verifiedEmails.count <= 1000,
              identities.values.allSatisfy(hash), sourceIdentities.values.allSatisfy(hash), verifiedEmails.values.allSatisfy(hash),
              seen.allSatisfy({ hash($0.key) && ResetCalendarInstant.isValid($0.value) }),
              previous.allSatisfy({ $0.key.count <= 2048 && hash($0.value.identity) }),
              Set(events.map(\.id)).count == events.count,
              events.allSatisfy({ hash($0.id) && hash($0.identity) && ResetCalendarInstant.isValid($0.createdAt) && ($0.windowID?.count ?? 0) <= 256 && $0.deadline.map(ResetCalendarInstant.isValid) ?? true }),
              notified.isSubset(of: Set(events.map(\.id))) else { throw ProviderError.invalidData }
    }

    static func identity(_ account: AccountConfig, reading: AccountReading, fallback: String?) -> String {
        if let epoch = reading.resetHistoryIdentity { return digest(account.id.uuidString + "|" + epoch) }
        if let key = reading.identityKey { return digest(account.id.uuidString + "|" + key) }
        return fallback ?? digest(account.id.uuidString + "|" + AccountEmail.sourceSignature(account))
    }
    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).hexString
    }

    @discardableResult
    mutating func update(accounts: [AccountConfig], readings: [UUID: AccountReading], preferences: QuotaInsightPreferences, now: Date) -> Bool {
        var capacityReached = false
        let cutoff = now.addingTimeInterval(-45 * 86_400)
        seen = seen.filter { $0.value >= cutoff && $0.value <= now.addingTimeInterval(ObservationClock.futureTolerance) }
        let configuredIDs = Set(accounts.map(\.id))
        let disabledPrefixes = Set(accounts.filter { !$0.enabled }.map { $0.id.uuidString + "/" })
        identities = identities.filter { configuredIDs.contains($0.key) }
        sourceIdentities = sourceIdentities.filter { configuredIDs.contains($0.key) }
        verifiedEmails = verifiedEmails.filter { configuredIDs.contains($0.key) }
        // Keep literal prefixes and traversal order, including unusual window suffixes.
        var previousByPrefix: [String: [(key: String, value: Observation)]] = [:]
        var next: [String: Observation] = [:]
        // Each active reading needs a login latch, even when earlier accounts fill the window budget.
        let activeIDs = Set(accounts.prefix(1000).lazy.filter { $0.enabled && readings[$0.id] != nil }.map(\.id))
        var remainingSlots = Self.observationLimit - activeIDs.count
        func retain(_ key: String, _ value: Observation) {
            if next[key] == nil {
                guard remainingSlots > 0 else { capacityReached = true; return }
                remainingSlots -= 1
            }
            next[key] = value
        }
        for (key, value) in previous {
            guard let separator = key.firstIndex(of: "/") else { continue }
            let prefix = String(key[...separator])
            previousByPrefix[prefix, default: []].append((key, value))
            // Disabling hides observations without turning it into account deletion.
            if disabledPrefixes.contains(prefix) { retain(key, value) }
        }
        var eventIDs = Set(events.map(\.id))
        for account in accounts.prefix(1000) where account.enabled {
            guard let reading = readings[account.id] else { continue }
            let base = Self.identity(account, reading: reading, fallback: sourceIdentities[account.id])
            if let old = sourceIdentities[account.id], old != base { verifiedEmails.removeValue(forKey: account.id) }
            sourceIdentities[account.id] = base
            if let email = AccountEmail.validated(reading.email) { verifiedEmails[account.id] = Self.digest(email.lowercased()) }
            let who = Self.digest(base + "|" + (verifiedEmails[account.id] ?? "unknown"))
            identities[account.id] = who
            let prefix = account.id.uuidString + "/"
            let authKey = prefix + "auth", oldAuth = previous[authKey]
            if reading.status == .needsAuth && (oldAuth?.identity != who || oldAuth?.status != .needsAuth) {
                emit(account, who, window: nil, kind: .authentication,
                     key: "auth|" + who + "|" + String(now.timeIntervalSince1970), now: now, eventIDs: &eventIDs)
            }
            let fresh = reading.isFresh(at: now)
            let authStatus: ReadingStatus = reading.status == .needsAuth ? .needsAuth : fresh ? .connected : oldAuth?.identity == who && oldAuth?.status == .needsAuth ? .needsAuth : reading.status
            next[authKey] = Observation(identity: who, status: authStatus)
            guard fresh, let observed = reading.observationTime else {
                for (key, value) in previousByPrefix[prefix] ?? [] where key != authKey && value.identity == who { retain(key, value) }
                continue
            }
            for window in reading.visibleWindows.prefix(64) {
                guard let remaining = Self.insightPercent(window) else { continue }
                let key = prefix + (QuotaWindowSemantics(window)?.selectionKey ?? window.id)
                let old = previous[key].flatMap { $0.identity == who ? $0 : nil }
                let reset = window.resetsAt
                // A freshly fetched envelope can still contain a pre-reset sample.
                // Keep the old deadline until the source itself crosses that boundary.
                if let old, let deadline = old.resetAt, deadline <= now, observed < deadline {
                    retain(key, old)
                    continue
                }
                let cycle: Date?
                if let deadline = old?.resetAt, deadline <= now, let reset, reset > deadline {
                    cycle = reset
                    emit(account, who, window: window.id, kind: .reset,
                         key: "reset|" + who + "|" + key + "|" + String(reset.timeIntervalSince1970), now: now, deadline: reset, eventIDs: &eventIDs)
                } else {
                    cycle = old == nil ? reset : old?.cycleAt
                }
                let cycleKey = cycle.map { String($0.timeIntervalSince1970) } ?? "unknown"
                var crossed: [(Int, String)] = []
                for threshold in preferences.thresholds {
                    let id = Self.digest("low|" + who + "|" + key + "|" + cycleKey + "|" + String(threshold))
                    if remaining > Double(threshold + 2) { seen.removeValue(forKey: id) }
                    else if remaining <= Double(threshold) && seen[id] == nil { crossed.append((threshold, id)) }
                }
                // Keep active latches instead of truncating by date after emission.
                // Otherwise a full catalog replays the discarded warnings every poll.
                if seen.count + crossed.count > Self.receiptLimit {
                    capacityReached = true
                } else if let severe = crossed.min(by: { $0.0 < $1.0 }) {
                    let eventID = Self.digest(severe.1 + "|" + String(now.timeIntervalSince1970))
                    if eventIDs.insert(eventID).inserted {
                        events.append(QuotaInsightEvent(id: eventID, accountID: account.id, identity: who, windowID: window.id,
                            kind: .low, createdAt: now, remaining: remaining, threshold: severe.0, deadline: reset))
                    }
                    for (_, id) in crossed { seen[id] = now }
                }
                retain(key, Observation(identity: who, status: .connected, resetAt: reset, cycleAt: cycle))
            }
            for card in Self.remindableCards(reading, now: now) {
                guard let expiry = card.expiresAt, expiry > now,
                      expiry.timeIntervalSince(now) <= Double(preferences.expiryHours) * 3600 else { continue }
                emit(account, who, window: nil, kind: .expiry,
                     key: "expiry|" + who + "|" + String(expiry.timeIntervalSince1970), now: now, deadline: expiry, eventIDs: &eventIDs)
            }
        }
        previous = next
        events = Array(events.filter { configuredIDs.contains($0.accountID) && identities[$0.accountID] == $0.identity && $0.createdAt >= cutoff }.suffix(100))
        let retainedIDs = Set(events.map(\.id)); notified.formIntersection(retainedIDs)
        return capacityReached || seen.count == Self.receiptLimit
    }

    private static func insightPercent(_ window: QuotaWindow) -> Double? {
        guard !window.unlimited, window.unit == "percent",
              let value = window.remainingPercent, value.isFinite, (0...100).contains(value) else { return nil }
        return value
    }

    static func remindableCards(_ reading: AccountReading, now: Date) -> [ResetCard] {
        let cards: [ResetCard], count: Int?
        if reading.resetCardsAvailable != nil || !reading.resetCards.isEmpty {
            cards = reading.resetCards
            count = ResetCardAvailability(reading: reading, at: now).availableCount
        } else if let report = reading.reportedResetCards, report.observationState(at: now) == .officialFresh {
            cards = report.cards; count = report.availability(at: now).availableCount
        } else { return [] }
        let known = cards.filter { $0.status == "available" && $0.expiresAt.map { $0 > now } == true }
            .sorted { $0.expiresAt! < $1.expiresAt! }
        return Array(known.prefix(max(0, count ?? known.count)))
    }

    func isActionable(_ event: QuotaInsightEvent, account: AccountConfig, reading: AccountReading,
                      preferences: QuotaInsightPreferences, now: Date) -> Bool {
        guard account.enabled else { return false }
        let base = Self.identity(account, reading: reading, fallback: sourceIdentities[account.id])
        let email = AccountEmail.validated(reading.email).map { Self.digest($0.lowercased()) }
            ?? (sourceIdentities[account.id] == base ? verifiedEmails[account.id] : nil)
        guard event.identity == Self.digest(base + "|" + (email ?? "unknown")) else { return false }
        if event.kind == .authentication { return reading.status == .needsAuth }
        guard reading.isFresh(at: now) else { return false }
        switch event.kind {
        case .low, .reset:
            guard let window = reading.visibleWindows.first(where: { $0.id == event.windowID }),
                  window.resetsAt == event.deadline, let remaining = Self.insightPercent(window) else { return false }
            if event.kind == .reset { return event.deadline != nil }
            guard let threshold = event.threshold, preferences.thresholds.contains(threshold) else { return false }
            return remaining <= Double(threshold)
        case .expiry:
            guard let deadline = event.deadline, deadline > now,
                  deadline.timeIntervalSince(now) <= Double(preferences.expiryHours) * 3600 else { return false }
            return Self.remindableCards(reading, now: now).contains { $0.expiresAt == deadline }
        case .authentication: return false
        }
    }

    private mutating func emit(_ account: AccountConfig, _ who: String, window: String?, kind: QuotaInsightEvent.Kind,
                               key: String, now: Date, deadline: Date? = nil, eventIDs: inout Set<String>) {
        let id = Self.digest(key)
        guard seen[id] == nil else { return }
        if seen.count < Self.receiptLimit { seen[id] = now }
        else if kind != .authentication { return }
        eventIDs.insert(id)
        events.append(QuotaInsightEvent(id: id, accountID: account.id, identity: who, windowID: window, kind: kind,
            createdAt: now, remaining: nil, threshold: nil, deadline: deadline))
    }

    static func attentionReason(_ reading: AccountReading?, now: Date, threshold: Int) -> String? {
        guard let reading else { return "等待首次读取" }
        guard reading.isFresh(at: now) else { return reading.displayStatus(at: now).title }
        if reading.visibleWindows.contains(where: { !$0.unlimited && $0.remainingPercent.map { $0 <= Double(threshold) } == true }) { return "余量低于 \(threshold)%" }
        return nil
    }
}
