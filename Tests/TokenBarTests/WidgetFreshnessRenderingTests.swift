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

    private func row() -> TokenBarWidgetAccount {
        .init(id: UUID(), email: "fixture@example.com", provider: "Codex", plan: nil, status: .connected,
              observedAt: observed, freshUntil: observed.addingTimeInterval(120), metrics: [metric])
    }
}
