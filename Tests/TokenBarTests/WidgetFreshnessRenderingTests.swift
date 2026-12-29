import Foundation
import XCTest
import TokenBarWidgetShared

final class WidgetFreshnessRenderingTests: XCTestCase {
    private let observed = Date(timeIntervalSince1970: 1_798_718_400) // 2026-12-31 12:00 UTC
    private let metric = TokenBarWidgetMetric(id: "weekly", label: "每周", value: "63%", remainingPercent: 63)

    func testWidgetValueUsesOneMarkerForRetainedStatusesAndAfterRankingGrace() {
        var account = row()
        XCTAssertEqual(account.displayValue(metric, at: observed), "63%")
        for status in [TokenBarWidgetStatus.stale, .awaitingClientRefresh, .unavailable, .needsAuth] {
            account.status = status
            XCTAssertEqual(account.displayValue(metric, at: observed), "~63%")
        }
        account.status = .connected
        XCTAssertEqual(account.displayValue(metric, at: observed.addingTimeInterval(121)), "~63%")
        XCTAssertEqual(account.displayValue(metric, at: observed.addingTimeInterval(3_600)), "~63%")
        XCTAssertEqual(account.displayValue(.init(id: "credits", label: "剩余点数", value: "∞", remainingPercent: nil),
                                            at: observed.addingTimeInterval(121)), "~∞")
    }

    func testOlderSnapshotsUseTheOriginalNumberWithoutRevivingUnknownStates() {
        var account = row()
        var metric = TokenBarWidgetMetric(id: "weekly", label: "每周", value: "20%", remainingPercent: 19.999)
        XCTAssertEqual(account.displayValue(metric, at: observed), "19.9%")
        XCTAssertEqual(TokenBarWidgetQuotaProgress(metric: metric, account: account, at: observed)?.tone, .low)
        account.status = .stale
        XCTAssertEqual(account.displayValue(metric, at: observed), "~19.9%")
        XCTAssertEqual(TokenBarWidgetQuotaProgress(metric: metric, account: account, at: observed)?.tone, .historical)
        metric.value = "—"
        XCTAssertEqual(account.displayValue(metric, at: observed), "—")
        metric.value = "∞"
        XCTAssertEqual(account.displayValue(metric, at: observed), "~∞")
    }

    func testWidgetResetCardsUseTheSameNumericMarker() {
        var account = row()
        account.resetCards = 2
        XCTAssertEqual(account.resetCardsLabel(at: observed), "重置卡 2")
        XCTAssertEqual(account.resetCardsLabel(at: observed.addingTimeInterval(121)), "重置卡 ~2")
        account.resetCards = 0
        XCTAssertEqual(account.resetCardsLabel(at: observed.addingTimeInterval(121)), "重置卡 ~0")
    }

    func testWidgetNeverObservedAndUnknownValuesStayDashes() {
        var account = row()
        account.observedAt = nil
        XCTAssertEqual(account.displayValue(metric, at: observed), "—")
        account = row()
        let unknown = TokenBarWidgetMetric(id: "weekly", label: "每周", value: "—", remainingPercent: nil)
        XCTAssertEqual(account.displayValue(unknown, at: observed.addingTimeInterval(121)), "—")
    }

    func testWidgetObservationLineUsesRealObservationAcrossDays() {
        let account = row()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        XCTAssertEqual(account.observationText(at: observed.addingTimeInterval(121), calendar: calendar),
                       "上次 " + formatter.string(from: observed))
        formatter.dateFormat = "M/d HH:mm"
        XCTAssertEqual(account.observationText(at: observed.addingTimeInterval(86_400), calendar: calendar),
                       "上次 " + formatter.string(from: observed))
    }

    func testWidgetResetTimeKeepsCompleteDateFormats() {
        let parts = DateComponents(year: 2027, month: 1, day: 2, hour: 3, minute: 4)
        XCTAssertEqual(WidgetResetTime.displayText(components: parts, currentYear: 2027), "1/2 03:04")
        XCTAssertEqual(WidgetResetTime.displayText(components: parts, currentYear: 2026), "2027/1/2 03:04")
        XCTAssertEqual(WidgetResetTime.displayText(components: parts, currentYear: nil), "2027/1/2 03:04")
        XCTAssertEqual(WidgetResetTime.accessibilityText(components: parts, timeZoneName: "UTC"), "2027年1月2日 03:04 UTC")
        let midnight = DateComponents(year: 2026, month: 12, day: 31, hour: 0, minute: 0)
        XCTAssertEqual(WidgetResetTime.displayText(components: midnight, currentYear: 2026), "12/31 00:00")
    }

    func testWidgetResetTimeRejectsEachMissingComponent() {
        let complete = DateComponents(year: 2027, month: 1, day: 2, hour: 3, minute: 4)
        for component in [Calendar.Component.year, .month, .day, .hour, .minute] {
            var incomplete = complete
            incomplete.setValue(nil, for: component)
            for currentYear: Int? in [2027, 2026, nil] {
                let text = WidgetResetTime.displayText(components: incomplete, currentYear: currentYear)
                XCTAssertEqual(text, "—", "Missing \(component)")
                XCTAssertEqual(FreshnessLevel.stale.formattedValue(text, observedAt: observed), "—")
            }
            XCTAssertNil(WidgetResetTime.accessibilityText(components: incomplete, timeZoneName: "UTC"), "Missing \(component)")
        }
        XCTAssertEqual(WidgetResetTime.displayText(components: DateComponents(), currentYear: 2026), "—")
        XCTAssertNil(WidgetResetTime.accessibilityText(components: DateComponents(), timeZoneName: "UTC"))
    }

    private func row() -> TokenBarWidgetAccount {
        .init(id: UUID(), email: "fixture@example.com", provider: "Codex", plan: nil, status: .connected,
              observedAt: observed, freshUntil: observed.addingTimeInterval(120), metrics: [metric])
    }
}
