import Foundation
import CryptoKit

/// Per-profile observations for verified direct connections. Only opaque keys
/// and actual samples go to disk; provider readings and sync payloads stay intact.
struct LocalQuotaHistory: Codable, Equatable {
    struct Series: Codable, Equatable {
        let owner: UUID
        let binding: String
        var emailDigest: String?
        var deadline: Date?
        var interrupted = false
        var points: [QuotaBalancePoint]
    }

    private(set) var series: [String: Series] = [:]
    static let limit = 256
    static let file = PersistenceFile<Self>(name: "local-quota-history.json", maximumBytes: 16 * 1_024 * 1_024,
                                           schemaVersion: 1, validate: { try $0.validate() })

    private func validate() throws {
        guard series.count <= Self.limit else { throw PersistenceError.invalidFile }
        for (key, item) in series {
            guard key.count == 64, item.binding.count == 64, item.emailDigest.map({ $0.count == 64 }) != false, !item.points.isEmpty,
                  item.points.count <= QuotaUsageTrend.maximumBalancePoints,
                  item.deadline.map(ResetCalendarInstant.isValid) != false else { throw PersistenceError.invalidFile }
            var previous: QuotaBalancePoint?
            for point in item.points {
                guard ResetCalendarInstant.isValid(point.at), (0...100).contains(point.remaining),
                      previous.map({ point.at > $0.at && (!point.connect || point.remaining <= $0.remaining) }) ?? !point.connect
                else { throw PersistenceError.invalidFile }
                previous = point
            }
        }
    }

    static func canRecord(account: AccountConfig, reading: AccountReading) -> Bool {
        guard account.enabled, account.provider == .codex || account.provider == .claude,
              account.snapshotSourceID == nil, let identity = reading.identityKey else { return false }
        return AccountIdentity.provenance(of: identity) == .verified
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).hexString
    }

    private static func binding(_ account: AccountConfig, _ reading: AccountReading) -> String {
        digest([account.id.uuidString, AccountEmail.sourceSignature(account), reading.identityKey ?? "",
                reading.resetHistoryIdentity ?? ""]
            .joined(separator: "\u{0}"))
    }

    private static func key(_ binding: String, _ window: QuotaWindow) -> String? {
        // Positional supplementary windows without a model can silently swap pools.
        guard window.group != "additional" || window.model?.isEmpty == false else { return nil }
        guard let semantics = QuotaWindowSemantics(window) else { return nil }
        return digest(binding + semantics.selectionKey)
    }

    /// Retain the last real observation per bucket. Never reconnect a removed
    /// break, including a balance increase, an outage or a reset.
    private static func compact(_ points: [QuotaBalancePoint], through end: Date) -> [QuotaBalancePoint] {
        var retained: [QuotaBalancePoint] = []
        var bucket: (Int, Int)?
        let epoch = end.addingTimeInterval(-QuotaHistoryRange.week.duration)
        for var point in points where point.at >= epoch {
            let age = end.timeIntervalSince(point.at)
            let step = age < 7200 ? 60 : age < 86400 ? 600 : 3600
            let next = (step, Int(point.at.timeIntervalSince1970) / step)
            if let bucket, bucket == next {
                let replaced = retained.removeLast()
                point.connect = point.connect && replaced.connect
            }
            if retained.isEmpty { point.connect = false }
            retained.append(point)
            bucket = next
        }
        return retained
    }

    mutating func interrupt(owner: UUID? = nil) {
        for key in series.keys where owner == nil || series[key]?.owner == owner {
            series[key]?.interrupted = true
        }
    }

    @discardableResult
    mutating func record(_ reading: AccountReading, account: AccountConfig, now: Date) -> Bool {
        guard Self.canRecord(account: account, reading: reading), reading.isFresh(at: now),
              let observed = reading.trustedObservation(at: now), ResetCalendarInstant.isValid(observed) else {
            interrupt(owner: account.id)
            return false
        }
        let binding = Self.binding(account, reading)
        let email = AccountEmail.validated(reading.email).map { Self.digest($0.lowercased()) }
        let previousCount = series.count
        if series.count >= Self.limit { prune(before: now.addingTimeInterval(-QuotaHistoryRange.week.duration)) }
        for (key, item) in series where item.owner == account.id {
            if item.binding != binding || (email != nil && item.emailDigest != nil && email != item.emailDigest) {
                series.removeValue(forKey: key)
            }
        }
        var changed = series.count != previousCount
        var seen = Set<String>()
        for window in reading.visibleWindows where window.usageTrend == nil {
            guard let value = window.remainingPercent, (0...100).contains(value),
                  let key = Self.key(binding, window), series[key] != nil || series.count < Self.limit,
                  reading.windows.filter({ $0.id == window.id }).count == 1,
                  window.startsAt.map({ $0 <= observed }) != false,
                  window.resetsAt.map({ ResetCalendarInstant.isValid($0) && $0 > observed }) != false else { continue }
            seen.insert(key)
            var item = series[key] ?? Series(owner: account.id, binding: binding, points: [])
            item.emailDigest = email ?? item.emailDigest
            let last = item.points.last
            if let last, observed <= last.at { continue }
            let connect = last.map { prior in
                !item.interrupted && observed.timeIntervalSince(prior.at) <= 180 && value <= prior.remaining &&
                    item.deadline.map { observed < $0 } != false &&
                    window.startsAt.map { $0 <= prior.at } != false
            } ?? false
            item.interrupted = false
            item.points.append(QuotaBalancePoint(at: observed, remaining: value, connect: connect))
            item.points = Self.compact(item.points, through: observed)
            item.deadline = window.resetsAt
            series[key] = item
            changed = true
        }
        for (key, item) in series where item.owner == account.id && !seen.contains(key) {
            series[key]?.interrupted = true
        }
        return changed
    }

    @discardableResult
    mutating func prune(before date: Date, excluding id: UUID? = nil) -> Bool {
        var changed = false
        for key in Array(series.keys) {
            guard var item = series[key] else { continue }
            if item.owner == id || item.points.last.map({ $0.at < date }) == true {
                series[key] = nil
                changed = true
            } else if item.points.first.map({ $0.at < date }) == true {
                item.points.removeAll { $0.at < date }
                item.points[0].connect = false
                series[key] = item
                changed = true
            }
        }
        return changed
    }

    func projecting(_ reading: AccountReading, account: AccountConfig, range: QuotaHistoryRange, now: Date) -> AccountReading {
        guard Self.canRecord(account: account, reading: reading), !MenuReadingCache.blocksFallback(reading),
              [.connected, .stale, .unavailable, .awaitingClientRefresh].contains(reading.status),
              let observed = reading.trustedObservation(at: now) else { return reading }
        let binding = Self.binding(account, reading)
        let email = AccountEmail.validated(reading.email).map { Self.digest($0.lowercased()) }
        var displayed = reading
        for index in reading.windows.indices {
            let window = reading.windows[index]
            guard window.usageTrend == nil, let key = Self.key(binding, window),
                  let item = series[key], item.owner == account.id, item.binding == binding,
                  email == nil || item.emailDigest == nil || email == item.emailDigest,
                  let last = item.points.last, observed >= last.at else { continue }
            let to = max(now, last.at)
            let from = to.addingTimeInterval(-range.duration)
            var points = item.points.filter { $0.at >= from }
            guard !points.isEmpty else { continue }
            points[0].connect = false
            var coverage = 0.0, used = 0.0
            for (a, b) in zip(points, points.dropFirst()) where b.connect {
                coverage += b.at.timeIntervalSince(a.at)
                used += a.remaining - b.remaining
            }
            let stale = item.interrupted || !reading.isFresh(at: now) || observed != last.at
            displayed.windows[index].usageTrend = QuotaUsageTrend(status: stale ? "stale" : coverage > 0 ? "ready" : "collecting",
                from: from, to: to, bucketSeconds: range == .hour ? 60 : range == .day ? 600 : 3600,
                balancePoints: points, totalUsed: coverage > 0 ? used : nil,
                coverageSeconds: coverage, observedAt: last.at)
        }
        return displayed
    }
}
