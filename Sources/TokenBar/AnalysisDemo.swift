import Foundation

/// Only the demo presentation path calls this. The persisted reading stays untouched.
enum DemoTrend {
    static func project(_ reading: AccountReading, range: QuotaHistoryRange) -> AccountReading {
        guard reading.status == .connected, let end = reading.lastSuccessAt,
              ResetCalendarInstant.isValid(end) else { return reading }
        let interval: TimeInterval
        switch range {
        case .hour: interval = 300
        case .day: interval = 3_600
        case .week: interval = 21_600
        }
        var projected = reading
        for (index, window) in reading.windows.enumerated() {
            guard window.usageTrend == nil, QuotaAnalysisRow.semantics(for: window, in: reading) != nil,
                  let remaining = window.remainingPercent, (0...100).contains(remaining),
                  let start = window.startsAt, let reset = window.resetsAt,
                  ResetCalendarInstant.isValid(start), ResetCalendarInstant.isValid(reset),
                  start <= end, end < reset else { continue }
            let elapsed = end.timeIntervalSince(start)
            let count = Int(min(elapsed, range.duration) / interval)
            var points: [QuotaBalancePoint] = []
            var used = 0.0, coverage = 0.0
            for slot in stride(from: count, through: 0, by: -1) {
                // Keep a visible example gap, and exclude it from both statistics.
                if count >= 6 && slot == count / 2 { continue }
                let age = Double(slot) * interval
                let at = end.addingTimeInterval(-age)
                let fraction = elapsed > 0 ? pow(age / elapsed, 1.0 / 3) : 0
                let balance = min(100, remaining + ((100 - remaining) * fraction).rounded())
                let connect = points.last.map { at.timeIntervalSince($0.at) <= interval } ?? false
                if let previous = points.last, connect {
                    used += previous.remaining - balance
                    coverage += at.timeIntervalSince(previous.at)
                }
                points.append(.init(at: at, remaining: balance, connect: connect))
            }
            projected.windows[index].usageTrend = QuotaUsageTrend(
                status: coverage > 0 ? "ready" : "collecting",
                from: end.addingTimeInterval(-range.duration), to: end, bucketSeconds: interval,
                balancePoints: points, totalUsed: coverage > 0 ? used : nil, coverageSeconds: coverage, observedAt: end)
        }
        return projected
    }
}
