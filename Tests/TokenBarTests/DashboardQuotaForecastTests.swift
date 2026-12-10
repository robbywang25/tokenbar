import Foundation
import XCTest
@testable import TokenBar

final class DashboardQuotaForecastTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)

    private func reading() -> AccountReading {
        let trend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3_600), to: now,
            bucketSeconds: 300, balancePoints: (0...5).map { index in
                QuotaBalancePoint(at: now.addingTimeInterval(Double(index - 5) * 120),
                    remaining: Double(95 - index), connect: index > 0)
            }, totalUsed: 5, coverageSeconds: 600, observedAt: now)
        return AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 90,
                resetsAt: now.addingTimeInterval(21_600), usageTrend: trend)])
    }

    @MainActor
    private func forecast(_ reading: AccountReading, at date: Date? = nil) -> DashboardQuotaForecast? {
        DashboardForecastCache().forecast(accountID: UUID(), reading: reading, now: date ?? now)
    }

    @MainActor
    func testTrustedForecastUsesExistingAnalysisAndPlainEstimateCopy() throws {
        let reading = reading()
        let window = reading.windows[0]
        let existing = try XCTUnwrap(window.usageTrend?.analysis(window: window, reading: reading, now: now).forecast)
        XCTAssertEqual(existing.minutesLeft, 180)
        let result = try XCTUnwrap(forecast(reading))
        XCTAssertEqual(result.text, "按最近速度约 3 小时后用完")
        XCTAssertEqual(result.accessibilityLabel, "每周，按最近速度约 3 小时后用完，预计早于下次重置")
    }

    @MainActor
    func testStaleReadingOrTrendHidesForecast() {
        XCTAssertNil(forecast(reading(), at: now.addingTimeInterval(120)))
        var stale = reading(); stale.status = .stale
        XCTAssertNil(forecast(stale))
        stale = reading(); stale.windows[0].usageTrend?.status = "stale"
        XCTAssertNil(forecast(stale))
        stale = reading(); stale.windows[0].usageTrend?.observedAt = now.addingTimeInterval(-121)
        XCTAssertNil(forecast(stale))
    }

    @MainActor
    func testInsufficientSamplesHideForecast() {
        var short = reading()
        short.windows[0].usageTrend?.balancePoints.removeFirst(2)
        XCTAssertNil(forecast(short))
        short = reading(); short.windows[0].usageTrend?.coverageSeconds = 599
        XCTAssertNil(forecast(short))
    }

    @MainActor
    func testRecentlyRecoveredQuotaHidesForecast() {
        var recovered = reading()
        recovered.windows[0].remainingPercent = 98
        recovered.windows[0].usageTrend?.balancePoints[5].remaining = 98
        recovered.windows[0].usageTrend?.balancePoints[5].connect = false
        XCTAssertNil(forecast(recovered))
    }

    @MainActor
    func testForecastAtOrAfterResetHidesForecast() {
        for seconds: Double in [3_600, 10_800] {
            var earlierReset = reading()
            earlierReset.windows[0].resetsAt = now.addingTimeInterval(seconds)
            XCTAssertNil(forecast(earlierReset))
        }
    }

    @MainActor
    func testUnknownResetHidesForecast() {
        var unknown = reading(); unknown.windows[0].resetsAt = nil
        XCTAssertNil(forecast(unknown))
    }

    @MainActor
    func testZeroSpeedAndEmptyQuotaHideForecast() {
        var idle = reading()
        let idlePoints = idle.windows[0].usageTrend!.balancePoints.map {
            var point = $0; point.remaining = 90; return point
        }
        idle.windows[0].usageTrend?.balancePoints = idlePoints
        XCTAssertNil(forecast(idle))
        var empty = reading(); empty.windows[0].remainingPercent = 0
        empty.windows[0].usageTrend?.balancePoints[5].remaining = 0
        XCTAssertNil(forecast(empty))
    }

    @MainActor
    func testSubMinuteEstimateNeverSaysZero() throws {
        var low = reading()
        low.windows[0].remainingPercent = 0.1
        let lowPoints = low.windows[0].usageTrend!.balancePoints.map {
            var point = $0; point.remaining -= 89.9; return point
        }
        low.windows[0].usageTrend?.balancePoints = lowPoints
        XCTAssertEqual(try XCTUnwrap(forecast(low)).text, "按最近速度约 1 分钟后用完")
    }

    @MainActor
    func testMultipleWindowsIdentifyEarliestTrustedWindowAndExcludeReserve() throws {
        var multiple = reading()
        var urgent = multiple.windows[0]
        urgent.id = "session"; urgent.label = "5 小时"; urgent.remainingPercent = 30
        let urgentPoints = urgent.usageTrend!.balancePoints.map {
            var point = $0; point.remaining -= 60; return point
        }
        urgent.usageTrend?.balancePoints = urgentPoints
        var reserve = urgent; reserve.id = "reserve"; reserve.group = "reserve"
        multiple.windows += [urgent, reserve]
        XCTAssertEqual(try XCTUnwrap(forecast(multiple)).text, "5 小时：按最近速度约 1 小时后用完")
        multiple.windows = [reserve]
        XCTAssertNil(forecast(multiple))
    }

    @MainActor
    func testCachedEstimateExpiresAndAgesWithoutReanalyzingHistory() throws {
        let cache = DashboardForecastCache(), id = UUID(), reading = reading()
        XCTAssertNotNil(cache.forecast(accountID: id, reading: reading, now: now))
        XCTAssertEqual(cache.analysisCount, 1)
        XCTAssertEqual(cache.forecast(accountID: id, reading: reading, now: now.addingTimeInterval(119))?.text,
            "按最近速度约 3 小时后用完")
        XCTAssertNil(cache.forecast(accountID: id, reading: reading, now: now.addingTimeInterval(120)))
        XCTAssertEqual(cache.analysisCount, 1)
        // A clock correction must run the existing future-time checks again.
        XCTAssertNil(cache.forecast(accountID: id, reading: reading, now: now.addingTimeInterval(-61)))
    }

    @MainActor
    func testCorrectionsWithSameTimestampAndSourceChangesInvalidateCachedResults() {
        let cache = DashboardForecastCache(), id = UUID()
        var current = ReadingCache(sourceSignature: "source-a", reading: reading())
        XCTAssertNotNil(cache.forecast(accountID: id, reading: current.reading!, now: now))
        var corrected = current
        corrected.reading?.windows[0].usageTrend?.balancePoints[3].connect = false
        cache.invalidate(previous: [id: current], current: [id: corrected])
        XCTAssertNil(cache.forecast(accountID: id, reading: corrected.reading!, now: now))
        XCTAssertEqual(cache.analysisCount, 2)
        cache.invalidate(previous: [id: corrected], current: [id: current])
        XCTAssertNotNil(cache.forecast(accountID: id, reading: current.reading!, now: now))
        corrected = current; corrected.sourceSignature = "source-b"
        cache.invalidate(previous: [id: current], current: [id: corrected])
        XCTAssertNotNil(cache.forecast(accountID: id, reading: corrected.reading!, now: now))
        XCTAssertEqual(cache.analysisCount, 4)
        current = corrected
        cache.invalidate(previous: [id: current], current: [:])
        XCTAssertNotNil(cache.forecast(accountID: id, reading: current.reading!, now: now))
        XCTAssertEqual(cache.analysisCount, 5)
    }
}
