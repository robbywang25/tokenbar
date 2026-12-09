import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class WidgetPublisherCadenceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_793_145_600)
    private let id = UUID()

    private func snapshot(at date: Date, percent: Int = 50) -> TokenBarWidgetSnapshot {
        TokenBarWidgetSnapshot(generatedAt: date, accounts: [TokenBarWidgetAccount(id: id, email: nil,
            provider: "Codex", plan: nil, status: .connected, observedAt: date,
            freshUntil: date.addingTimeInterval(120),
            metrics: [TokenBarWidgetMetric(id: "quota", label: "额度", value: "\(percent)%", remainingPercent: Double(percent))])])
    }

    @MainActor
    func testTenSecondPollingDoesNotRenewUnchangedWidgetLeaseMoreThanFortyEightTimesPerHour() async {
        var date = start
        var writes: [TokenBarWidgetSnapshot] = []
        var reloads = 0
        let publisher = WidgetSnapshotPublisher(write: { writes.append($0) }, reload: { reloads += 1 },
            notificationCenter: NotificationCenter(), currentMaxPollInterval: { _ in 10 }, now: { date })
        publisher.submit(snapshot(at: date))
        await publisher.flush()
        for tick in 1...360 {
            date = start.addingTimeInterval(Double(tick) * 10)
            publisher.submit(snapshot(at: date))
            await publisher.flush()
        }
        XCTAssertEqual(writes.count - 1, 45)
        XCTAssertLessThanOrEqual(writes.count - 1, 48)
        XCTAssertEqual(reloads, writes.count)
        XCTAssertTrue(zip(writes, writes.dropFirst()).allSatisfy {
            $1.generatedAt.timeIntervalSince($0.generatedAt) >= 75
        })
    }

    @MainActor
    func testSixtySecondHiddenPollingRenewsBeforeEveryLeaseExpiresWithAtMostSixtyRenewalsPerHour() async throws {
        var date = start
        var writes: [TokenBarWidgetSnapshot] = []
        var reloads = 0
        let publisher = WidgetSnapshotPublisher(write: { writes.append($0) }, reload: { reloads += 1 },
            notificationCenter: NotificationCenter(), currentMaxPollInterval: { _ in 60 }, now: { date })
        publisher.submit(snapshot(at: date))
        await publisher.flush()
        for tick in 1...60 {
            date = start.addingTimeInterval(Double(tick) * 60)
            let previousDeadline = try XCTUnwrap(writes.last?.accounts.first?.freshUntil)
            XCTAssertLessThan(date.addingTimeInterval(WidgetSnapshotPublisher.minimumReloadInterval), previousDeadline)
            publisher.submit(snapshot(at: date))
            await publisher.flush()
            XCTAssertEqual(writes.last?.generatedAt, date)
            XCTAssertEqual(writes.last?.accounts.first?.freshnessLevel(at: date), .fresh)
        }
        XCTAssertEqual(writes.count - 1, 60)
        XCTAssertEqual(reloads, writes.count)
    }

    @MainActor
    func testRenewalLeadReevaluatesCurrentPollingCadenceOnEverySubmission() async {
        var date = start
        var interval: TimeInterval = 10
        var writes: [TokenBarWidgetSnapshot] = []
        let publisher = WidgetSnapshotPublisher(write: { writes.append($0) }, reload: {},
            notificationCenter: NotificationCenter(), currentMaxPollInterval: { _ in interval }, now: { date })
        publisher.submit(snapshot(at: date))
        await publisher.flush()
        date = start.addingTimeInterval(30)
        publisher.submit(snapshot(at: date))
        await publisher.flush()
        XCTAssertEqual(writes.count, 1)
        interval = 60
        publisher.submit(snapshot(at: date))
        await publisher.flush()
        XCTAssertEqual(writes.count, 2)
    }

    @MainActor
    func testVisualChangeWritesImmediatelyAndReloadsAtThrottleWithoutWaitingForLeaseRenewal() async {
        var date = start
        var writes: [TokenBarWidgetSnapshot] = []
        var reloads = 0
        let publisher = WidgetSnapshotPublisher(write: { writes.append($0) }, reload: { reloads += 1 },
            notificationCenter: NotificationCenter(), currentMaxPollInterval: { _ in 10 }, now: { date })
        publisher.submit(snapshot(at: date))
        await publisher.flush()
        date = start.addingTimeInterval(10)
        publisher.submit(snapshot(at: date, percent: 49))
        await publisher.flush()
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes.last?.accounts.first?.metrics.first?.value, "49%")
        XCTAssertEqual(reloads, 1)
        date = start.addingTimeInterval(30)
        publisher.submit(snapshot(at: date, percent: 48))
        await publisher.flush()
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(reloads, 2)
    }
}
