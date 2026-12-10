import Foundation
import XCTest
@testable import TokenBar

final class UsageMetricTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)
    private func stamp(_ offset: TimeInterval = 0) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)) }
    private func metric() -> [String: Any] {
        ["id": "project-requests", "label": "项目请求", "value": 42, "unit": "requests", "startsAt": stamp(-86400), "endsAt": stamp(), "observedAt": stamp()]
    }
    private func parse(_ metrics: [Any], windows: [[String: Any]] = []) throws -> AccountReading {
        let document: [String: Any] = ["status": "connected", "product": "gemini-api", "checkedAt": stamp(), "lastSuccessAt": stamp(), "sourceCollectedAt": stamp(), "windows": windows, "usageMetrics": metrics]
        return try ProviderClient.parseSnapshot(JSONSerialization.data(withJSONObject: document), at: now)
    }
    func testUsageOnlySuccessHasNoInventedQuotaAndStalesByMetricObservation() throws {
        let r = try parse([metric()])
        XCTAssertTrue(r.isFresh(at: now)); XCTAssertTrue(r.windows.isEmpty); XCTAssertNil(r.credits)
        XCTAssertEqual(r.usageMetrics?.first?.value, 42); XCTAssertEqual(r.product, "gemini-api")
        XCTAssertFalse(r.hasVisibleQuota); XCTAssertTrue(r.hasUsageMetrics)
        XCTAssertNil(try GodSyncProjection.reading(r)["usageMetrics"])
        XCTAssertNil(try GodSyncProjection.reading(r)["product"])
        var old = metric(); old["observedAt"] = stamp(-300); old["endsAt"] = stamp(-300)
        XCTAssertEqual(try parse([old]).status, .stale)
    }
    func testZeroObservedUsageIsValidButMalformedUsageCannotCreateSuccess() throws {
        var zero = metric(); zero["value"] = 0
        XCTAssertEqual(try parse([zero]).usageMetrics?.first?.value, 0)
        for value: Any in [true, -1, 1.5, "42", 9_007_199_254_740_992.0] {
            var m = metric(); m["value"] = value
            XCTAssertThrowsError(try parse([m]))
        }
        var wrong = metric(); wrong["unit"] = "percent"
        XCTAssertThrowsError(try parse([wrong]))
        wrong = metric(); wrong["endsAt"] = stamp(120)
        XCTAssertThrowsError(try parse([wrong]))
        XCTAssertThrowsError(try parse([metric(), metric()]))
        XCTAssertThrowsError(try parse([]))
    }

    func testCredentialStyleLabelsAreRejectedWithoutDiscardingValidQuota() throws {
        let windows: [[String: Any]] = [["id": "weekly", "label": "每周", "remainingPercent": 75]]
        for label in ["Bearer synthetic-token", "bEaReR synthetic-token", "eyJsynthetic.payload", "EYJSYNTHETIC",
                      "sk-synthetic-key", "SK-SYNTHETIC", "项目 secret synthetic", "项目 bearer synthetic"] {
            var unsafe = metric(); unsafe["label"] = label
            XCTAssertNil(UsageMetric.parse([unsafe], checkedAt: now, lastSuccessAt: now), label)
            XCTAssertThrowsError(try parse([unsafe]), label)
            let reading = try parse([unsafe], windows: windows)
            XCTAssertNil(reading.usageMetrics, label)
            XCTAssertEqual(reading.windows.map(\.remainingPercent), [75], label)
            XCTAssertEqual(reading.windows.map(\.id), ["weekly"], label)
            XCTAssertEqual(reading.status, .connected, label)
            XCTAssertEqual(reading.lastSuccessAt, now, label)
            XCTAssertTrue(reading.isFresh(at: now), label)
        }
    }

    func testLegitimateChineseAndCustomMetricLabelsRemainUnchanged() throws {
        for label in ["项目请求", "过去 24 小时 · 输入/输出（测试）", "项目：请求数 #1", "API requests (daily)"] {
            var valid = metric(); valid["label"] = label
            let reading = try parse([valid])
            XCTAssertEqual(reading.usageMetrics?.first?.label, label)
            XCTAssertEqual(reading.usageMetrics?.first?.value, 42)
            XCTAssertTrue(reading.isFresh(at: now))
        }
    }
}
