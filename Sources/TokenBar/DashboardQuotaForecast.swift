import Foundation

struct DashboardQuotaForecast: Equatable {
    let text: String
    let accessibilityLabel: String

    init(windowTitle: String, minutesLeft: Double, multipleWindows: Bool) {
        let duration: String
        if minutesLeft.rounded() < 60 {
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
/// freshness and locate the current 30-minute segment; they never walk historical points.
@MainActor
final class DashboardForecastCache {
    private struct Candidate {
        let windowTitle: String
        let projection: PreparedQuotaForecast
    }
    private struct Entry {
        let analyzedAt: Date
        let multipleWindows: Bool
        let candidates: [Candidate]
    }
    private var entries: [UUID: Entry] = [:]
    private(set) var analysisCount = 0

    func reset() { entries.removeAll() }

    func invalidate(previous: [UUID: ReadingCache], current: [UUID: ReadingCache]) {
        // Revisions change on reading writes, including same-timestamp corrections.
        // Menu/email writes retain the revision and never deep-compare history.
        for id in Array(entries.keys) {
            if previous[id]?.sourceSignature != current[id]?.sourceSignature ||
                previous[id]?.readingRevision != current[id]?.readingRevision {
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
                guard let projection = trend.preparedForecast(window: window, reading: reading) else { return nil }
                let title = window.title + (window.model.map { " · " + $0 } ?? "")
                return Candidate(windowTitle: title, projection: projection)
            }
            entry = Entry(analyzedAt: now, multipleWindows: windows.count > 1, candidates: candidates)
            entries[accountID] = entry
        }
        let forecasts = entry.candidates.compactMap { candidate -> (String, QuotaForecast)? in
            guard let forecast = candidate.projection.forecast(at: now), forecast.beforeReset == true,
                  forecast.burnPerHour.isFinite, forecast.burnPerHour > 0 else { return nil }
            return (candidate.windowTitle, forecast)
        }
        guard let first = forecasts.min(by: { $0.1.minutesLeft < $1.1.minutesLeft }) else { return nil }
        return DashboardQuotaForecast(windowTitle: first.0,
            minutesLeft: first.1.minutesLeft, multipleWindows: entry.multipleWindows)
    }
}
