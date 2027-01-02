import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class BalancePrecisionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_800_000)
    private let us = Locale(identifier: "en_US")

    func testAmountsStayOnTheirOwnSideOfEachBoundary() {
        for (value, expected) in [
            (-0.0, "0"), (0.0001, "<0.01"), (0.01, "0.01"), (0.01999, "0.01"),
            (0.29, "0.29"), (1.0.nextDown, "0.99"), (19.999, "19.99"),
            (20, "20"), (49.999, "49.99"), (99.999, "99.99"), (100, "100"),
            (100.0.nextDown, "99.99"), (1_234.567, "1,234.56")
        ] {
            XCTAssertEqual(QuotaDisplay.amount(value, locale: us), expected, String(value))
        }
        XCTAssertEqual(QuotaDisplay.amount(19.999, locale: Locale(identifier:"de_DE")), "19,99")
        for invalid: Double? in [nil, .nan, .infinity, -0.01] {
            XCTAssertNil(QuotaDisplay.amount(invalid, locale: us))
        }
    }

    func testEveryTenthAndImmediatePredecessor() {
        func label(_ count: Int) -> String {
            if count == 0 { return "<0.1%" }
            return count.isMultiple(of: 10) ? "\(count / 10)%" : "\(count / 10).\(count % 10)%"
        }
        for count in 1...1000 {
            let exact = Double(count) / 10
            XCTAssertEqual(QuotaDisplay.percent(exact), label(count))
            let below = exact.nextDown
            if QuotaDisplay.percent(below) != label(count - 1) {
                XCTFail("\(below) should display \(label(count - 1)), got \(QuotaDisplay.percent(below) ?? "nil")")
                break
            }
        }
    }

    func testComplementsFromAllSupportedUsedPercentFields() throws {
        for (used, expected, text) in [(99.9, 0.1, "0.1%"), (99.7, 0.3, "0.3%"), (80.2, 19.8, "19.8%"),
                                       (0, 100, "100%"), (100, 0, "0%"), (99.999, 0.001, "<0.1%")] {
            func json(_ payload: [String: Any]) throws -> Data {
                try JSONSerialization.data(withJSONObject:payload)
            }
            let readings = [
                try ProviderClient.parseCodex(json(["rate_limit":["primary_window":["used_percent":used]]]), at: now),
                try ProviderClient.parseClaude(json(["five_hour":["utilization":used]]), at: now),
                try ProviderClient.parseGrok(json(["config":["creditUsagePercent":used]]), at: now),
                try ProviderClient.parseGrok(json(["kind":"planUsage", "usedPercent":used]), at: now),
            ]
            for reading in readings {
                let window = try XCTUnwrap(reading.windows.first)
                XCTAssertEqual(window.remainingPercent, expected, "used=\(used)")
                XCTAssertEqual(window.displayValue,text, "used=\(used)")
                XCTAssertEqual(AnalysisText.percent(window.remainingPercent),text)
            }
        }
    }

    func testDerivedRatiosRetainExactTenthsAndOriginalCounts() throws {
        for (remaining, limit, expected) in [(0.011, 1.0, 1.1), (0.29, 1.0, 29.0),
                                             (0.2, 0.4, 50.0), (0.19999, 1.0, 19.999)] {
            let window = try ProviderClient.snapshotWindow(["remaining":remaining,"limit":limit], index: 0)
            XCTAssertEqual(window.remainingPercent,expected)
            XCTAssertEqual(window.remaining,remaining)
            XCTAssertEqual(window.limit,limit)
        }
        let supplied = try ProviderClient.snapshotWindow(["remaining":0.29,"limit":1.0,"remainingPercent":19.999], index: 0)
        XCTAssertEqual(supplied.remainingPercent,19.999)
        XCTAssertEqual(supplied.displayValue, "19.9%")
    }
}
