import Foundation

struct DashboardQuotaForecast: Equatable {
    let text: String
    let accessibilityLabel: String

    init(windowTitle: String, minutesLeft: Double, multipleWindows: Bool) {
        let duration: String
        if minutesLeft < 60 {
            duration = "\(max(1, minutesLeft.rounded()).formatted(.number.precision(.fractionLength(0)))) 分钟"
        } else {
            let hours = max(0.1, (minutesLeft / 60 * 10).rounded() / 10)
            duration = "\(hours.formatted(.number.precision(.fractionLength(0...1)))) 小时"
        }
        let estimate = "按最近速度约 \(duration)后用完"
        text = multipleWindows ? "\(windowTitle)：\(estimate)" : estimate
        accessibilityLabel = "\(windowTitle)，\(estimate)，预计早于下次重置"
    }
}

/// Analyze each new account reading once. Rendering and clock ticks only check
/// freshness and age the cached estimate; they never walk historical points.
@MainActor
final class DashboardForecastCache {
    private struct Candidate {
        let windowTitle: String
        let runsOutAt: Date
        let freshUntil: Date
    }
    private struct Entry {
        let analyzedAt: Date
        let multipleWindows: Bool
        let candidates: [Candidate]
    }
    private var entries: [UUID: Entry] = [:]
    private(set) var analysisCount = 0

    func invalidate(previous: [UUID: ReadingCache], current: [UUID: ReadingCache]) {
        // Compare only on writes, never from a SwiftUI body. Also invalidate a
        // changed source even when it happens to return the same timestamps.
        for id in Array(entries.keys) {
            if previous[id]?.sourceSignature != current[id]?.sourceSignature ||
                previous[id]?.reading != current[id]?.reading {
                entries.removeValue(forKey: id)
            }
        }
    }

    func forecast(accountID: UUID, reading: AccountReading, now: Date) -> DashboardQuotaForecast? {
        guard reading.isFresh(at: now) else { return nil }
        let entry: Entry
        if let cached = entries[accountID], now >= cached.analyzedAt {
            entry = cached
        } else {
            let windows = reading.visibleWindows
            let candidates = windows.compactMap { window -> Candidate? in
                guard let trend = window.usageTrend else { return nil }
                analysisCount += 1
                let analysis = trend.analysis(window: window, reading: reading, now: now)
                guard analysis.status == "ready", let forecast = analysis.forecast,
                      forecast.beforeReset == true, forecast.burnPerHour.isFinite, forecast.burnPerHour > 0,
                      forecast.minutesLeft.isFinite, forecast.minutesLeft > 0,
                      let observed = trend.observedAt, let last = trend.balancePoints.last else { return nil }
                return Candidate(windowTitle: window.title, runsOutAt: now.addingTimeInterval(forecast.minutesLeft * 60),
                    freshUntil: min(observed, last.at).addingTimeInterval(120))
            }
            entry = Entry(analyzedAt: now, multipleWindows: windows.count > 1, candidates: candidates)
            entries[accountID] = entry
        }
        guard let first = entry.candidates.filter({ now <= $0.freshUntil && $0.runsOutAt > now })
            .min(by: { $0.runsOutAt < $1.runsOutAt }) else { return nil }
        return DashboardQuotaForecast(windowTitle: first.windowTitle,
            minutesLeft: first.runsOutAt.timeIntervalSince(now) / 60, multipleWindows: entry.multipleWindows)
    }
}
