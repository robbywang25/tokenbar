import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class FreshnessLevelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_212_800)

    func testSharedClassificationHasExactlyTwoLevelsAndOneAgeBoundary() {
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: now), .fresh)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now.addingTimeInterval(-119.999), at: now), .fresh)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now.addingTimeInterval(-120), at: now), .stale)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now.addingTimeInterval(60), at: now), .fresh)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now.addingTimeInterval(60.001), at: now), .stale)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: nil, at: now), .stale)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: false, observedAt: now, at: now), .stale)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: now, historical: true), .stale)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: Date(timeIntervalSince1970: .nan)), .stale)
    }

    func testSourceMetricAndResetBoundsAreCheckedByOneClassifier() {
        for delta: Double in [-120, 61] {
            XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: now,
                sourceObservedAt: now.addingTimeInterval(delta)), .stale)
            XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: now,
                additionalObservations: [now.addingTimeInterval(delta)]), .stale)
        }
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: now, sourceTimeRequired: true), .stale)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: now, resetsAt: [now]), .stale)
        XCTAssertEqual(FreshnessLevel.classify(isConnected: true, observedAt: now, at: now,
            resetsAt: [now.addingTimeInterval(0.001)]), .fresh)
        XCTAssertEqual(FreshnessLevel.deadline(observedAt: now, sourceObservedAt: now.addingTimeInterval(-30),
            additionalObservations: [now.addingTimeInterval(-60)], resetsAt: [now.addingTimeInterval(80)]), now.addingTimeInterval(60))
    }

    func testReadingAdapterMatchesWidgetAtEveryBoundaryAndRetainedStatus() {
        var reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 42,
                                  resetsAt: now.addingTimeInterval(80))], sourceCollectedAt: now.addingTimeInterval(-60))
        var row = TokenBarWidgetAccount(id: UUID(), email: nil, provider: "Codex", plan: nil, status: .connected,
            observedAt: now, freshUntil: reading.freshnessDeadline, metrics: [], valueObservedAt: reading.observationTime)
        for offset: Double in [0, 59.999, 60, 120, 3_600] {
            let date = now.addingTimeInterval(offset)
            XCTAssertEqual(reading.freshnessLevel(at: date), row.freshnessLevel(at: date))
        }
        for status in [ReadingStatus.stale, .awaitingClientRefresh, .unavailable, .needsAuth] {
            reading.status = status
            row.status = TokenBarWidgetStatus(rawValue: status.rawValue)!
            XCTAssertEqual(reading.freshnessLevel(at: now), .stale)
            XCTAssertEqual(row.freshnessLevel(at: now), .stale)
        }
        reading.status = .connected
        reading.windows = [QuotaWindow(id: "reserve", label: "Reserve", remainingPercent: 10, resetsAt: now, group: "reserve")]
        XCTAssertEqual(reading.freshnessLevel(at: now), .fresh, "Hidden Reserve resets must not stale visible balances.")
    }

    func testObservationFormattingUsesSuppliedCalendarAndNeverWriteTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let sample = ISO8601DateFormatter().date(from: "2026-12-02T23:59:00Z")!
        XCTAssertEqual(FreshnessLevel.stale.observationText(observedAt: sample, at: sample, calendar: calendar), "上次 23:59")
        XCTAssertEqual(FreshnessLevel.stale.observationText(observedAt: sample, at: sample.addingTimeInterval(120), calendar: calendar), "上次 12/2 23:59")
        XCTAssertNil(FreshnessLevel.fresh.observationText(observedAt: sample, at: sample, calendar: calendar))
        XCTAssertEqual(FreshnessLevel.stale.formattedValue("∞", observedAt: sample), "~∞")
        XCTAssertEqual(FreshnessLevel.stale.formattedValue("0%", observedAt: sample), "~0%")
        XCTAssertEqual(FreshnessLevel.stale.formattedValue("—", observedAt: sample), "—")
        XCTAssertEqual(FreshnessLevel.stale.formattedValue("0%", observedAt: nil), "—")
    }

    func testObservationFormattingRejectsUnrepresentableFiniteDateComponents() {
        var calendar = Calendar(identifier: .chinese)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let observedAt = Date(timeIntervalSince1970: .greatestFiniteMagnitude)
        XCTAssertTrue(observedAt.timeIntervalSince1970.isFinite)
        XCTAssertEqual(FreshnessLevel.observationTime(observedAt, at: now, calendar: calendar), "时间未知")
        XCTAssertEqual(FreshnessLevel.stale.observationText(observedAt: observedAt, at: now, calendar: calendar), "上次 时间未知")
        XCTAssertNil(FreshnessLevel.fresh.observationText(observedAt: observedAt, at: now, calendar: calendar))
        // Foundation formats this Gregorian instant normally on every OS version; it is still past year 10000.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(secondsFromGMT: 0)!
        let farFuture = Date(timeIntervalSince1970: 300_000_000_000)
        XCTAssertEqual(FreshnessLevel.observationTime(farFuture, at: now, calendar: gregorian), "时间未知")
        XCTAssertEqual(FreshnessLevel.observationTime(Date(timeIntervalSince1970: -86_400), at: now, calendar: gregorian), "时间未知")
        XCTAssertEqual(FreshnessLevel.stale.observationText(observedAt: farFuture, at: now, calendar: gregorian), "上次 时间未知")
    }
}
