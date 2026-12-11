import Foundation
import XCTest
@testable import TokenBar

final class UsageMetricTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)
    private func stamp(_ offset: TimeInterval = 0) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)) }
    private func metric(id: String = "project-requests") -> [String: Any] {
        ["id": id, "label": "项目请求", "value": 42, "unit": "requests", "startsAt": stamp(-86400), "endsAt": stamp(), "observedAt": stamp()]
    }
    private func parse(_ metrics: [Any], windows: [[String: Any]] = []) throws -> AccountReading {
        let document: [String: Any] = ["status": "connected", "product": "gemini-api", "checkedAt": stamp(), "lastSuccessAt": stamp(), "sourceCollectedAt": stamp(), "windows": windows, "usageMetrics": metrics]
        return try ProviderClient.parseSnapshot(JSONSerialization.data(withJSONObject: document), at: now)
    }

    func testObservationIsComputedOnceBeforeMetricRowsAndReusedInBothDisplayPaths() throws {
        // This performance contract concerns SwiftUI closure placement. A text
        // assertion catches repeated formatting without adding production counters.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/TokenBar/UsageMetricsView.swift"))
        let rows = try XCTUnwrap(source.range(of: "ForEach("))
        let beforeRows = source[..<rows.lowerBound]
        let metricRows = source[rows.lowerBound...]
        XCTAssertEqual(source.components(separatedBy: "presentation.observation()").count - 1, 1)
        XCTAssertTrue(beforeRows.contains("let observation = presentation.observation()"))
        XCTAssertEqual(source.components(separatedBy: "AccountReadingPresentation(reading:").count - 1, 1)
        XCTAssertTrue(beforeRows.contains("let presentation = AccountReadingPresentation(reading: reading, at: now)"))
        XCTAssertTrue(metricRows.contains("presentation.value(metric.displayValue)"))
        XCTAssertFalse(metricRows.contains("displayText(reading:"))
        XCTAssertFalse(metricRows.contains("AccountReadingPresentation("))
        XCTAssertFalse(metricRows.contains("presentation.observation()"))
        XCTAssertTrue(metricRows.contains(".help(observation ?? metric.label)"))
        XCTAssertTrue(metricRows.contains("else if let observation {"))
    }

    func testReusedPresentationPreservesFreshStaleAndUnobservedMetricText() throws {
        let reading = try parse([metric(), metric(id: "other")])
        var unobserved = reading
        unobserved.lastSuccessAt = nil
        unobserved.sourceCollectedAt = nil
        let cases = [(reading, now, "42 requests"),
                     (reading, now.addingTimeInterval(121), "~42 requests"),
                     (unobserved, now, "—")]
        for (reading, time, expectedValue) in cases {
            let presentation = AccountReadingPresentation(reading: reading, at: time)
            for metric in try XCTUnwrap(reading.usageMetrics) {
                let reused = metric.label + " 已用 " + presentation.value(metric.displayValue)
                XCTAssertEqual(reused, metric.label + " 已用 " + expectedValue)
                XCTAssertEqual(reused, metric.displayText(reading: reading, at: time))
            }
        }
    }

    func testObservationReusePreservesFreshStaleCrossDayAndUnobservedText() throws {
        let reading = try parse([metric(), metric(id: "other")])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertNil(AccountReadingPresentation(reading: reading, at: now).observation(calendar: calendar))
        let time = String(format: "%02d:%02d", calendar.component(.hour, from: now), calendar.component(.minute, from: now))
        XCTAssertEqual(AccountReadingPresentation(reading: reading, at: now.addingTimeInterval(121)).observation(calendar: calendar),
                       "上次 " + time)
        let date = "\(calendar.component(.month, from: now))/\(calendar.component(.day, from: now)) "
        XCTAssertEqual(AccountReadingPresentation(reading: reading, at: now.addingTimeInterval(86_400)).observation(calendar: calendar),
                       "上次 " + date + time)
        let unobserved = AccountReading(status: .unavailable, checkedAt: now, lastSuccessAt: nil, windows: [])
        XCTAssertNil(AccountReadingPresentation(reading: unobserved, at: now).observation(calendar: calendar))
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

    func testCredentialShapedLabelsAreHiddenWithoutDroppingTheMetric() throws {
        for label in ["Bearer synthetic-token", "bEaReR synthetic-token", "eyJhbGciOiJIUzI1NiJ9.payload",
                      "sk-abcdefghijklmnop1234", "SK-ABCDEFGHIJKLMNOP1234", "项目 bearer abc123"] {
            var unsafe = metric(); unsafe["label"] = label
            let metrics = try XCTUnwrap(UsageMetric.parse([unsafe, metric(id: "other")], checkedAt: now, lastSuccessAt: now), label)
            XCTAssertEqual(metrics.map(\.label), [UsageMetric.redactedLabel, "项目请求"], label)
            XCTAssertEqual(metrics.first?.value, 42, label)
            let reading = try parse([unsafe])
            XCTAssertEqual(reading.usageMetrics?.first?.label, UsageMetric.redactedLabel, label)
            XCTAssertEqual(reading.status, .connected, label)
        }
    }

    func testOrdinaryLabelsThatContainCredentialWordsStayVisible() throws {
        for label in ["Task-1", "Ask-Gemini", "Disk-IO", "Risk-score", "Secret Manager", "KeyJob", "SurveyJob",
                      "EYJ team", "sk-short", "Bearer"] {
            var valid = metric(); valid["label"] = label
            XCTAssertEqual(try parse([valid]).usageMetrics?.first?.label, label, label)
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
