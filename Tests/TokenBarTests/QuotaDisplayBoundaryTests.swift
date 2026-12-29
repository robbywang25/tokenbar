import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class QuotaDisplayBoundaryTests: XCTestCase {
    private func window(_ percent: Double?) -> QuotaWindow {
        QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent)
    }

    func testLabelsNeverRoundAcrossAnAlertOrStatusBoundary() {
        for (remaining, compact, normal) in [
            (0, "0%", "0%"), (0.001, "<1%", "<0.1%"),
            (0.999, "<1%", "0.9%"), (1, "1%", "1%"),
            (9.999, "9%", "9.9%"), (10, "10%", "10%"),
            (19.99, "19%", "19.9%"), (20, "20%", "20%"),
            (49.999, "49%", "49.9%"), (50, "50%", "50%"),
            (99.999, "99%", "99.9%"), (100, "100%", "100%")
        ] {
            let item = window(remaining)
            XCTAssertEqual(item.menuBarValue, compact)
            XCTAssertEqual(item.displayValue, normal)
            XCTAssertEqual(AnalysisText.percent(remaining), normal)
            XCTAssertEqual(AnalysisText.percent(remaining, stale: true), "~" + normal)
            XCTAssertEqual(item.remainingPercent, remaining)
        }
    }

    func testEveryConfigurableIntegerBoundaryAndDecimals() throws {
        for boundary in 1...100 {
            let below = Double(boundary).nextDown
            XCTAssertEqual(QuotaDisplay.percent(below), "\(boundary - 1).9%")
            XCTAssertEqual(QuotaDisplay.percent(Double(boundary)), "\(boundary)%")
            XCTAssertEqual(QuotaDisplay.percent(below, compact: true), boundary == 1 ? "<1%" : "\(boundary - 1)%")
        }
        for tenth in 1...999 {
            let value = Double(tenth) / 10
            let text = try XCTUnwrap(QuotaDisplay.percent(value))
            XCTAssertEqual(Double(text.dropLast()), value)
        }
    }

    func testPersonalThresholdsNeverSayEqualAndBelowAtOnce() {
        for threshold in [1, 3, 10, 17, 20, 50, 82, 99] {
            let value = Double(threshold).nextDown
            let event = QuotaInsightEvent(id: "low", accountID: UUID(), identity: "fixture", windowID: "weekly",
                                          kind: .low, createdAt: .now, remaining: value, threshold: threshold, deadline: nil)
            XCTAssertEqual(event.message(windowLabel: "每周"), "每周剩余 \(threshold - 1).9%（低于 \(threshold)%）")
            XCTAssertEqual(event.remaining, value)
        }
    }

    func testPositiveBalancesAndRealZeroRemainDifferent() {
        for tiny in [Double.leastNonzeroMagnitude, 0.004, 0.0099] {
            let balance = QuotaWindow(id: "credit", label: "点数", remainingPercent: nil, remaining: tiny, unit: "credits")
            XCTAssertEqual(balance.displayValue, "<0.01 credits")
        }
        XCTAssertEqual(QuotaWindow(id: "credit", label: "点数", remainingPercent: nil, remaining: -0.0, unit: "credits").displayValue, "0 credits")
        XCTAssertNil(window(nil).menuBarValue)
        XCTAssertEqual(window(nil).displayValue, "未提供")
        for invalid in [Double.nan, -.infinity, -0.1, 100.1] {
            XCTAssertNil(window(invalid).menuBarValue)
            XCTAssertEqual(AnalysisText.percent(invalid, stale: true), "—")
        }
    }
}
