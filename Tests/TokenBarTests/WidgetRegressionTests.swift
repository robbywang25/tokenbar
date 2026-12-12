import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class WidgetRegressionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)

    private func row(_ lifetime: TimeInterval) -> TokenBarWidgetAccount {
        TokenBarWidgetAccount(id: UUID(), email: nil, provider: "Codex", plan: nil, status: .connected,
            observedAt: now, freshUntil: now.addingTimeInterval(lifetime),
            metrics: [TokenBarWidgetMetric(id: "weekly", label: "每周", value: "50%", remainingPercent: 50)])
    }

    @MainActor
    func testShortenedDeadlinePublishesEvenWhenAnotherAccountStillExpiresFirst() async throws {
        var date = now
        var writes: [TokenBarWidgetSnapshot] = []
        var reloads = 0
        let publisher = WidgetSnapshotPublisher(write: { writes.append($0) }, reload: { reloads += 1 },
            notificationCenter: NotificationCenter(), currentMaxPollInterval: { _ in 10 }, now: { date })
        var snapshot = TokenBarWidgetSnapshot(generatedAt: date, accounts: [row(65), row(120)])
        publisher.submit(snapshot)
        await publisher.flush()
        // A reset outside the three displayed metrics now limits the second account.
        date = now.addingTimeInterval(10)
        snapshot.generatedAt = date
        snapshot.accounts[1].freshUntil = now.addingTimeInterval(80)
        try snapshot.validate()
        publisher.submit(snapshot)
        await publisher.flush()
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes.last, snapshot)
        // If the correction will take effect before the normal reload throttle, notify WidgetKit now.
        date = now.addingTimeInterval(12)
        snapshot.generatedAt = date
        snapshot.accounts[1].freshUntil = now.addingTimeInterval(14)
        publisher.submit(snapshot)
        await publisher.flush()
        XCTAssertEqual(writes.last, snapshot)
        XCTAssertEqual(reloads, 2)
    }

    @MainActor
    func testHistoricalTimeCorrectionPublishesOnceWithoutRepublishingHostRereads() async throws {
        var date = now
        var writes: [TokenBarWidgetSnapshot] = []
        let publisher = WidgetSnapshotPublisher(write: { writes.append($0) }, reload: {},
            notificationCenter: NotificationCenter(), now: { date })
        var account = row(120)
        account.status = .stale
        account.freshUntil = nil
        account.valueObservedAt = now.addingTimeInterval(-4_000)
        account.rankingObservedAt = account.valueObservedAt
        publisher.submit(TokenBarWidgetSnapshot(generatedAt: date, accounts: [account]))
        await publisher.flush()
        XCTAssertEqual(writes.first?.accounts.first?.rankingTier(at: date), 2)

        date = now.addingTimeInterval(10)
        account.valueObservedAt = now.addingTimeInterval(-300)
        account.rankingObservedAt = account.valueObservedAt
        let corrected = TokenBarWidgetSnapshot(generatedAt: date, accounts: [account])
        try corrected.validate()
        publisher.submit(corrected)
        await publisher.flush()
        date = now.addingTimeInterval(20)
        account.observedAt = date
        publisher.submit(TokenBarWidgetSnapshot(generatedAt: date, accounts: [account]))
        await publisher.flush()
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes.last, corrected)
        XCTAssertEqual(writes.last?.accounts.first?.rankingTier(at: date), 0)
    }

    @MainActor
    func testRankingGraceUsesEarliestAPIObservationEvenForPreviouslyWrittenSnapshots() throws {
        try withStore { store in
            let config = account("fixture")
            store.accounts = [config]
            let sample = now.addingTimeInterval(-3_599)
            store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                credits: 50, sourceCollectedAt: now.addingTimeInterval(-30), usageMetrics: [
                    UsageMetric(id: "requests", label: "请求", value: 42, unit: "requests",
                        startsAt: sample.addingTimeInterval(-3_600), endsAt: sample, observedAt: sample)
                ])
            var snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
            try snapshot.validate()
            XCTAssertEqual(snapshot.accounts.first?.rankingObservedAt, sample)
            let expiry = now.addingTimeInterval(1)
            XCTAssertTrue(TokenBarWidgetTimeline.dates(snapshot: snapshot, after: now,
                before: now.addingTimeInterval(900)).contains(expiry))
            snapshot.accounts[0].rankingObservedAt = now.addingTimeInterval(-30)
            try snapshot.validate()
            XCTAssertEqual(snapshot.accounts[0].rankingTier(at: now), 0)
            XCTAssertEqual(snapshot.accounts[0].rankingTier(at: expiry), 2)
            store.readings[config.id]?.usageMetrics?[0].observedAt = now.addingTimeInterval(61)
            let invalid = try XCTUnwrap(store.widgetSnapshot(at: now))
            try invalid.validate()
            XCTAssertEqual(invalid.accounts[0].rankingTier(at: now), 1)
            XCTAssertNil(invalid.accounts[0].rankingObservedAt)
        }
    }

    @MainActor
    func testUrgencySelectsSmallWidgetWithoutReorderingEqualWeightOverview() throws {
        try withStore { store in
            let first = account("fixture-a"), second = account("fixture-b")
            store.accounts = [second, first]
            for (config, percent) in [(first, 1.0), (second, 90.0)] {
                store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                    windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent,
                        resetsAt: now.addingTimeInterval(86_400), startsAt: now.addingTimeInterval(-6 * 86_400))])
            }
            let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
            XCTAssertEqual(snapshot.rankedAccounts(at: now).first?.id, second.id)
            XCTAssertEqual(snapshot.displayOrderedAccounts().map(\.id), [first.id, second.id])
        }
    }

    private func account(_ id: String) -> AccountConfig {
        AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile,
            location: "/fixture/unused.json", sourceAccountID: id, serviceLabel: "Codex")
    }

    @MainActor
    private func withStore(_ body: (AppStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.WidgetRegressionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        try body(AppStore(directory: root, startTimers: false, defaults: defaults))
    }
}
