import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class DashboardFreshnessRenderingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_212_800)

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func reading(status: ReadingStatus = .connected, age: TimeInterval = 0) -> AccountReading {
        AccountReading(status: status, checkedAt: now, lastSuccessAt: now.addingTimeInterval(-age),
                       windows: [QuotaWindow(id: "quota", label: "额度", remainingPercent: 42,
                                             resetsAt: now.addingTimeInterval(3_600))])
    }

    func testCompactAndExpandedCardsUseOneValuePresentation() {
        let fresh = AccountReadingPresentation(reading: reading(), at: now)
        XCTAssertEqual(fresh.freshness, .fresh)
        XCTAssertEqual(fresh.value("42%"), "42%")
        XCTAssertNil(fresh.observation(calendar: calendar))

        let retained = AccountReadingPresentation(reading: reading(age: 121), at: now)
        XCTAssertEqual(retained.freshness, .stale)
        XCTAssertEqual(retained.value("42%"), "~42%")
        XCTAssertEqual(retained.value("120 点"), "~120 点")
        XCTAssertEqual(retained.value("2 张"), "~2 张")
        XCTAssertEqual(retained.value("不限量"), "~不限量")
        XCTAssertTrue(retained.observation(calendar: calendar)?.hasPrefix("上次 ") == true)
    }

    func testFailedAndAwaitingCardsRetainValueWhileNeverReadKeepsDash() {
        for status in [ReadingStatus.stale, .awaitingClientRefresh, .unavailable] {
            let retained = AccountReadingPresentation(reading: reading(status: status), at: now)
            XCTAssertEqual(retained.value("42%"), "~42%")
        }
        var unseen = reading(status: .unavailable)
        unseen.lastSuccessAt = nil
        let presentation = AccountReadingPresentation(reading: unseen, at: now)
        XCTAssertEqual(presentation.value("42%"), "—")
        XCTAssertEqual(presentation.value("—"), "—")
        XCTAssertNil(presentation.observation(calendar: calendar))
        XCTAssertEqual(AccountReadingPresentation(reading: reading(age: 121), at: now).value("未提供"), "—")
    }

    func testUsageMetricRenderingUsesRetainedMarkerAndRealObservation() {
        let observed = now.addingTimeInterval(-300)
        let metric = UsageMetric(id: "requests", label: "项目请求", value: 42, unit: "requests",
                                 startsAt: now.addingTimeInterval(-3_600), endsAt: observed, observedAt: observed)
        var reading = reading()
        reading.usageMetrics = [metric]
        XCTAssertEqual(metric.displayText(reading: reading, at: now), "项目请求 已用 ~42 requests")
        let presentation = AccountReadingPresentation(reading: reading, at: now)
        XCTAssertEqual(presentation.observedAt, observed)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = calendar.isDate(observed, inSameDayAs: now) ? "HH:mm" : "M/d HH:mm"
        XCTAssertEqual(presentation.observation(calendar: calendar), "上次 " + formatter.string(from: observed))
    }
}
