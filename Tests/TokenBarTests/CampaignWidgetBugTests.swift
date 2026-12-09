import AppKit
import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class CampaignWidgetBugTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)
    private func account(_ service: String = "Codex") -> AccountConfig {
        AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: "/fixture.json", serviceLabel: service)
    }
    private func reading(_ percent: Double, observed: Date? = nil) -> AccountReading {
        AccountReading(status: .connected, checkedAt: now, lastSuccessAt: observed ?? now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent,
                resetsAt: now.addingTimeInterval(86_400), startsAt: now.addingTimeInterval(-6 * 86_400))])
    }
    private func fixture(_ body: (URL, UserDefaults) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "CampaignWidgetBugTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        try body(root, defaults)
    }

    func testTenPercentNoticeStillFiresAfterTwentyPercentInSameCycle() throws {
        try fixture { root, defaults in
            let a = account(), preferences = QuotaInsightPreferences()
            let center = NoticeCenter(persistence: PersistenceStore(directory: root), defaults: defaults,
                insightPreferences: preferences, insightState: QuotaInsightState())
            var notices = center.preferences
            notices.lowBalance = true; notices.useBeforeReset = false; notices.quietEnd = notices.quietStart
            center.updatePreferences(notices)
            var state = QuotaInsightState()
            for percent in [15.0, 5] {
                let r = reading(percent)
                state.update(accounts: [a], readings: [a.id: r], preferences: preferences, now: now)
                XCTAssertNotNil(center.takeNext(accounts: [a], readings: [a.id: r], insightState: state,
                    insightPreferences: preferences, now: now, timeZone: TimeZone(secondsFromGMT: 0)!, identity: { _ in "测试" }))
            }
            XCTAssertEqual(center.receipts.count, 2)
        }
    }

    func testRearmedLowNoticeAtSameInstantCannotPersistDuplicateEventIDs() throws {
        let a = account(); var state = QuotaInsightState()
        for percent in [15.0, 24, 15] {
            state.update(accounts: [a], readings: [a.id: reading(percent)], preferences: QuotaInsightPreferences(), now: now)
        }
        XCTAssertEqual(state.events.count, 1)
        XCTAssertNoThrow(try state.validate())
        try fixture { root, defaults in
            let store = PersistenceStore(directory: root)
            let file = PersistenceFile<QuotaInsightState>(name: "quota-insights.json", validate: { try $0.validate() })
            try store.save(state, to: file)
            guard case .loaded = store.load(file) else { return XCTFail("Saved events must be readable") }
        }
    }

    @MainActor
    func testInvalidNoticeStateIsRejectedBeforeReplacingSavedFile() throws {
        try fixture { root, defaults in
            let store = AppStore(directory: root, startTimers: false, defaults: defaults)
            store.storeInsights.persistInsights()
            let file = root.appendingPathComponent("quota-insights.json")
            let original = try Data(contentsOf: file)
            store.insightState.seen["invalid"] = now
            store.storeInsights.persistInsights()
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertTrue(store.issues.contains { $0.key == .insightsWriteFailed })
        }
    }

    func testSlightlyFutureQuotaObservationStillCreatesAndDeliversNotice() throws {
        try fixture { root, defaults in
            let a = account(), r = reading(5, observed: now.addingTimeInterval(60))
            var state = QuotaInsightState()
            state.update(accounts: [a], readings: [a.id: r], preferences: QuotaInsightPreferences(), now: now)
            XCTAssertEqual(state.events.count, 1)
            let center = NoticeCenter(persistence: PersistenceStore(directory: root), defaults: defaults,
                insightPreferences: QuotaInsightPreferences(), insightState: QuotaInsightState())
            var notices = center.preferences; notices.lowBalance = true; notices.quietEnd = notices.quietStart
            center.updatePreferences(notices)
            if !state.events.isEmpty { state.events[0].createdAt = now.addingTimeInterval(60) }
            XCTAssertNotNil(center.takeNext(accounts: [a], readings: [a.id: r], insightState: state,
                insightPreferences: QuotaInsightPreferences(), now: now, timeZone: TimeZone(secondsFromGMT: 0)!, identity: { _ in "测试" }))
            state = QuotaInsightState()
            state.update(accounts: [a], readings: [a.id: reading(5, observed: now.addingTimeInterval(61))], preferences: QuotaInsightPreferences(), now: now)
            XCTAssertTrue(state.events.isEmpty)
        }
    }

    func testSlightlyFutureResetObservationIsArchivedWithoutMovingResetDeadline() {
        let a = account(); var history = ResetCalendarHistory()
        for skew in [0.0, 60, 61] {
            var r = reading(50, observed: now.addingTimeInterval(skew))
            r.sourceCollectedAt = r.lastSuccessAt; r.sourceCollectedAtPresent = true
            history = ResetCalendarHistory()
            history.incorporate(account: a, previous: nil, next: r, at: now)
            XCTAssertEqual(history.records(for: a, reading: r).count, skew <= 60 ? 1 : 0)
        }
    }

    func testSyncWithoutIdentityFieldsPreservesVerifiedHistoryOwner() {
        let a = account(); var r = reading(50)
        r.identityKey = "synthetic-owner"; r.email = "fixture@example.test"; r.resetHistoryIdentity = "synthetic-epoch"
        var history = ResetCalendarHistory()
        history.incorporate(account: a, previous: nil, next: r, at: now)
        let before = history.accounts[a.id]
        for empty in [nil, ""] as [String?] {
            r.identityKey = empty; r.email = empty; r.resetHistoryIdentity = empty
            history.mergeSynced([], account: a, reading: r, at: now)
            XCTAssertEqual(history.accounts[a.id]?.identityKey, before?.identityKey)
            XCTAssertEqual(history.accounts[a.id]?.verifiedEmailDigest, before?.verifiedEmailDigest)
            XCTAssertEqual(history.accounts[a.id]?.sourceHistoryIdentity, before?.sourceHistoryIdentity)
            XCTAssertNil(history.accounts[a.id]?.quarantined)
        }
    }

    @MainActor
    func testNumberedCursorUsesAPIWindowForUrgency() throws {
        try fixture { root, defaults in
            let store = AppStore(directory: root, startTimers: false, defaults: defaults), a = account("Cursor 2")
            store.accounts = [a]
            var r = reading(100)
            r.windows[0].id = "auto"
            var api = r.windows[0]; api.id = "API"; api.remainingPercent = 0; api.label = "其他模型"
            r.windows.append(api); store.readings[a.id] = r
            XCTAssertEqual(try XCTUnwrap(store.widgetSnapshot(at: now)).accounts[0].urgencyWindow?.remainingPercent, 0)
            store.readings[a.id]?.windows.removeLast()
            XCTAssertNil(try XCTUnwrap(store.widgetSnapshot(at: now)).accounts[0].urgencyWindow)
        }
    }

    func testLargeMetricSelectionIncludesThirdMetricAndKeepsCompactLimit() {
        let metrics = (0..<3).map { TokenBarWidgetMetric(id: "window-\($0)", label: "额度", value: "50%", remainingPercent: 50) }
        let row = TokenBarWidgetAccount(id: UUID(), email: nil, provider: "Codex", plan: nil, status: .connected,
            observedAt: now, freshUntil: now.addingTimeInterval(120), metrics: metrics)
        XCTAssertEqual(row.displayMetrics().count, 3)
        XCTAssertEqual(row.displayMetrics(limit: 2).count, 2)
    }

    @MainActor
    func testUrgentNinthAccountSurvivesCapAndSnapshotKeepsRealTotal() throws {
        try fixture { root, defaults in
            let store = AppStore(directory: root, startTimers: false, defaults: defaults)
            store.accounts = (1...12).map { account("Codex \($0)") }
            for a in store.accounts { store.readings[a.id] = reading(0) }
            let urgent = store.accounts[8]
            store.readings[urgent.id] = reading(100)
            let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
            XCTAssertEqual(snapshot.accounts.count, 8)
            XCTAssertEqual(snapshot.rankedAccounts(at: now).first?.id, urgent.id)
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
            XCTAssertEqual(raw["totalAccountCount"] as? Int, 12)
        }
    }

    func testPollingAtSixtySecondsRenewsWidgetLeaseBeforeOldSnapshotExpires() {
        let first = TokenBarWidgetSnapshot(generatedAt: now, accounts: [TokenBarWidgetAccount(id: UUID(), email: nil,
            provider: "Codex", plan: nil, status: .connected, observedAt: now, freshUntil: now.addingTimeInterval(120), metrics: [])])
        let baseline = WidgetSnapshotPublisher.shouldPublish(first, previousDigests: nil, previousEarliestFreshUntil: nil, at: now)
        var next = first; next.generatedAt = now.addingTimeInterval(60)
        next.accounts[0].observedAt = next.generatedAt; next.accounts[0].freshUntil = next.generatedAt.addingTimeInterval(120)
        XCTAssertTrue(WidgetSnapshotPublisher.shouldPublish(next, previousDigests: baseline.digests,
            previousEarliestFreshUntil: baseline.earliestFreshUntil, at: next.generatedAt,
            leadTime: WidgetSnapshotPublisher.leaseRenewalLeadTime(pollInterval: 60)).publish)
    }
    func testTimelineKeepsRankingAndCardExpiryBeyondNextReadButDropsSupersededRefreshEntries() {
        let nextRead = now.addingTimeInterval(900)
        let row = TokenBarWidgetAccount(id: UUID(), email: nil, provider: "Codex", plan: nil, status: .connected,
            observedAt: now, freshUntil: now.addingTimeInterval(120), metrics: [], resetCards: 3,
            resetCardExpirations: [now.addingTimeInterval(300), nextRead, nextRead.addingTimeInterval(1)])
        let dates = TokenBarWidgetTimeline.dates(snapshot: TokenBarWidgetSnapshot(generatedAt: now, accounts: [row]), after: now, before: nextRead)
        XCTAssertEqual(dates, [now, now.addingTimeInterval(120), now.addingTimeInterval(300), nextRead,
            nextRead.addingTimeInterval(1), now.addingTimeInterval(3600)])
        var longFresh = row
        longFresh.freshUntil = nextRead.addingTimeInterval(100)
        let extended = TokenBarWidgetTimeline.dates(snapshot: TokenBarWidgetSnapshot(generatedAt: now, accounts: [longFresh]), after: now, before: nextRead)
        XCTAssertFalse(extended.contains(nextRead.addingTimeInterval(100)))
        XCTAssertFalse(extended.contains(now.addingTimeInterval(60)))
    }

    func testTotalAccountCountRemainsCompatibleAndRejectsImpossibleCounts() throws {
        let legacy = TokenBarWidgetSnapshot(generatedAt: now, accounts: [])
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        raw.removeValue(forKey: "totalAccountCount")
        let decoded = try JSONDecoder().decode(TokenBarWidgetSnapshot.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(decoded.accountCount, 0)
        var invalid = decoded; invalid.totalAccountCount = -1
        XCTAssertThrowsError(try invalid.validate())
    }

    @MainActor
    func testFailedWidgetWriteIsRetriedWithoutAdvancingDedupState() async {
        var attempts = 0, reloads = 0
        let publisher = WidgetSnapshotPublisher(write: { _ in
            attempts += 1
            if attempts == 1 { throw TokenBarWidgetSnapshotError.unavailableFile }
        }, reload: { reloads += 1 }, notificationCenter: NotificationCenter())
        let snapshot = TokenBarWidgetSnapshot(generatedAt: Date(), accounts: [])
        publisher.submit(snapshot)
        await publisher.flush()
        XCTAssertEqual(reloads, 0)
        publisher.submit(snapshot)
        await publisher.flush()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(reloads, 1)
    }

    @MainActor
    func testSystemWakeRepublishesLastWidgetSnapshotWithoutPollingOrFresheningIt() async {
        let center = NotificationCenter()
        let written = expectation(description: "initial and wake writes"); written.expectedFulfillmentCount = 2
        var reloads = 0
        let snapshot = TokenBarWidgetSnapshot(generatedAt: now, accounts: [])
        let publisher = WidgetSnapshotPublisher(write: { value in
            XCTAssertEqual(value.generatedAt, snapshot.generatedAt)
            written.fulfill()
        }, reload: { reloads += 1 }, notificationCenter: center)
        publisher.submit(snapshot)
        await publisher.flush()
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await fulfillment(of: [written], timeout: 2)
        await publisher.flush()
        XCTAssertEqual(reloads, 2)
    }

    func testRenewalLeadCoversPollingAndThrottledReloadWithSpareTime() {
        for interval in [10.0, 60, 120] {
            XCTAssertEqual(WidgetSnapshotPublisher.leaseRenewalLeadTime(pollInterval: interval),
                interval + WidgetSnapshotPublisher.minimumReloadInterval + 5)
        }
    }

    @MainActor
    func testRevertingSnapshotWhileWriteIsPendingStillPublishesLatestValues() async {
        let started = expectation(description: "changed snapshot write started")
        let release = DispatchSemaphore(value: 0)
        var writes: [TokenBarWidgetSnapshot] = []
        let publisher = WidgetSnapshotPublisher(write: { snapshot in
            writes.append(snapshot)
            if writes.count == 2 {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
        }, reload: {}, notificationCenter: NotificationCenter())
        let first = TokenBarWidgetSnapshot(generatedAt: Date(), accounts: [])
        var changed = first; changed.totalAccountCount = 1
        publisher.submit(first)
        await publisher.flush()
        publisher.submit(changed)
        await fulfillment(of: [started], timeout: 2)
        publisher.submit(first)
        release.signal()
        await publisher.flush()
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(writes.last, first)
    }

}
