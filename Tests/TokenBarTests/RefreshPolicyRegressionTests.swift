import AppKit
import XCTest
@testable import TokenBar

@MainActor
final class RefreshPolicyRegressionTests: XCTestCase {
    private func withScheduler(_ test: (AppStore, RefreshScheduler) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.RefreshPolicy." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let client = ProviderClient(credentialReader: { _, _ in throw ProviderError.needsAuth },
                                    httpReader: { _ in throw ProviderError.unavailable })
        let store = AppStore(directory: root, client: client, startTimers: false, defaults: defaults)
        defer {
            store.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        store.refreshScheduler.start()
        try await test(store, store.refreshScheduler)
    }

    func testInactiveSessionStaysPausedThroughSystemAndScreenWake() async throws {
        try await withScheduler { store, scheduler in
            var rounds = 0
            store.beforeRefresh = { rounds += 1 }
            var pauses: [Bool] = []
            scheduler.onIdleChange = { pauses.append($0) }
            let center = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification,
                         NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                         NSWorkspace.screensDidWakeNotification, NSWorkspace.screensDidWakeNotification] {
                center.post(name: name, object: nil)
                await Task.yield()
            }
            XCTAssertEqual(rounds, 0)
            XCTAssertEqual(scheduler.activeTimerCount, 0)
            XCTAssertTrue(scheduler.diagnosticsPollingState.sleeping)
            XCTAssertEqual(pauses, [true])

            center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
            for _ in 0..<100 where scheduler.activeTimerCount != 2 { await Task.yield() }
            XCTAssertEqual(rounds, 1)
            XCTAssertEqual(scheduler.activeTimerCount, 2)
            XCTAssertEqual(pauses, [true, false])
        }
    }

    func testQueuedPollDoesNotStartWhilePausedOrRunAgainOnWake() async throws {
        try await withScheduler { store, scheduler in
            var rounds = 0
            store.beforeRefresh = { rounds += 1 }
            scheduler.pauseForIdle()
            await scheduler.refresh(bypassBackoff: false, scheduled: true)
            XCTAssertEqual(rounds, 0)
            XCTAssertNil(store.lastRefresh)
            await scheduler.resumeFromIdle()
            XCTAssertEqual(rounds, 1)
        }
    }

    func testScheduledFollowUpMergedBeforePauseWaitsUntilWake() async throws {
        try await withScheduler { store, scheduler in
            var rounds = 0
            store.beforeRefresh = {
                rounds += 1
                if rounds == 1 {
                    await scheduler.refresh(bypassBackoff: false, scheduled: true)
                    scheduler.pauseForIdle()
                }
            }
            await scheduler.refresh()
            XCTAssertEqual(rounds, 1)
            XCTAssertEqual(scheduler.activeTimerCount, 0)
            await scheduler.resumeFromIdle()
            XCTAssertEqual(rounds, 2)
        }
    }

    func testSkippedAutomaticChecksPreserveTheLastAttemptTime() async throws {
        try await withScheduler { store, scheduler in
            let account = AccountConfig(provider: .snapshot, name: "Limited", method: .snapshotURL,
                                        location: "https://synthetic.invalid/limited")
            store.accounts = [account]
            await scheduler.refresh()
            let attempted = try XCTUnwrap(store.lastRefresh)
            let key = scheduler.refreshSourceKey(account)
            XCTAssertNotNil(scheduler.backoff.entries[key])
            await scheduler.refresh(bypassBackoff: false)
            XCTAssertEqual(store.lastRefresh, attempted, "A skipped retry is not a check")
            scheduler.backoff.reset(key)
            await scheduler.refresh(bypassBackoff: false, scheduled: true)
            XCTAssertEqual(store.lastRefresh, attempted, "The next poll is not due yet")
            store.accounts[0].enabled = false
            await scheduler.refresh()
            XCTAssertEqual(store.lastRefresh, attempted, "A disabled account is never checked")
        }
    }

    func testDemoKeepsClockOnlyAndExitRearmsPolling() async throws {
        try await withScheduler { store, scheduler in
            store.loadDemo()
            XCTAssertEqual(scheduler.activeTimerCount, 1)
            XCTAssertNil(scheduler.diagnosticsPollingState.nextPollIn)
            XCTAssertFalse(scheduler.diagnosticsPollingState.active)
            store.exitDemo()
            XCTAssertEqual(scheduler.activeTimerCount, 2)
            XCTAssertNotNil(scheduler.diagnosticsPollingState.nextPollIn)
            XCTAssertTrue(scheduler.diagnosticsPollingState.active)
        }
    }

    func testOnlyStaleAccountIsRateLimitedSoOpeningPanelLeavesFreshAccountAlone() async throws {
        try await withScheduler { store, scheduler in
            let limited = AccountConfig(provider: .snapshot, name: "Limited", method: .snapshotURL, location: "https://synthetic.invalid/limited")
            let fresh = AccountConfig(provider: .snapshot, name: "Fresh", method: .snapshotURL, location: "https://synthetic.invalid/fresh")
            store.accounts = [limited, fresh]
            let now = Date()
            store.setReading(AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now), for: fresh)
            let key = scheduler.refreshSourceKey(limited)
            scheduler.backoff.record(key, status: .unavailable, error: .rateLimited(retryAfter: 900), at: now)
            var rounds = 0
            store.beforeRefresh = { rounds += 1 }
            scheduler.setVisibility(panel: true)
            for _ in 0..<30 { await Task.yield() }
            XCTAssertEqual(rounds, 0)
            XCTAssertEqual(store.readings[fresh.id]?.status, .connected)

            await scheduler.refresh()
            XCTAssertEqual(rounds, 1, "Only the explicit refresh should bypass the temporary delay")
            XCTAssertEqual(scheduler.backoff.entries[key]?.failures, 2)
        }
    }
}
