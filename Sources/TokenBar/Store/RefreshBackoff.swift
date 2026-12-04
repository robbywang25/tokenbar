import Foundation

/// Volatile source health; identity changes never inherit another source's delay.
struct RefreshBackoff {
    struct Entry {
        var failures: Int
        // A configuration failure cannot recover without a different connection.
        var retryAt: Date?
    }
    private(set) var entries: [String: Entry] = [:]

    func remaining(_ key: String, at date: Date) -> Int? {
        guard let retryAt = entries[key]?.retryAt, retryAt > date else { return nil }
        return max(1, Int(min(Double(Int32.max), ceil(retryAt.timeIntervalSince(date)))))
    }

    func shouldRefresh(_ key: String, at date: Date, bypassBackoff: Bool) -> Bool {
        guard let entry = entries[key] else { return true }
        guard entry.retryAt != nil else { return false }
        return bypassBackoff || remaining(key, at: date) == nil
    }

    mutating func record(_ key: String, status: ReadingStatus, error: ProviderError? = nil, at date: Date) {
        if status == .invalidConfiguration || error == .invalidConfiguration {
            entries[key] = Entry(failures: 0, retryAt: nil)
            return
        }
        if (status == .connected || status == .stale) && error == nil {
            entries.removeValue(forKey: key)
            return
        }
        let failures = min((entries[key]?.failures ?? 0) + 1, 6)
        var delay = min(600, 20 * pow(2, Double(failures - 1)))
        if status == .needsAuth || status == .awaitingClientRefresh { delay = 600 }
        if case .rateLimited(let retryAfter) = error, let retryAfter, retryAfter.isFinite {
            delay = max(delay, max(0, retryAfter))
        }
        entries[key] = Entry(failures: failures, retryAt: date.addingTimeInterval(delay))
    }

    mutating func reset(_ key: String) { entries.removeValue(forKey: key) }
}
