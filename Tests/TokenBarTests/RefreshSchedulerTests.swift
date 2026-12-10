import AppKit
import Foundation
import XCTest
@testable import TokenBar

final class RefreshSchedulerTests: XCTestCase {
    func testResultLookupTraversesInputOnceAcrossLargeBatchAndKeepsFirstMatch() {
        let counter = LookupVisitCounter()
        let rows = (0..<1_000).map { (id: $0, value: "first-\($0)") } + [(id: 999, value: "duplicate")]
        let lookup = RefreshResultLookup(CountedLookupSequence(values: rows, counter: counter), key: { $0.id })
        for id in (0..<1_000).reversed() {
            XCTAssertEqual(lookup[id]?.value, "first-\(id)")
        }
        XCTAssertNil(lookup[1_000])
        XCTAssertEqual(counter.visits, rows.count, "Result lookups must not scan the input for every account")
    }

    func testExponentialDelayCapsAndSuccessStartsTheSequenceAgain() {
        var backoff = RefreshBackoff()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for expected in [20, 40, 80, 160, 320, 600, 600, 600] {
            backoff.record("a", status: .unavailable, at: now)
            XCTAssertEqual(backoff.remaining("a", at: now), expected)
        }
        backoff.record("a", status: .connected, at: now)
        XCTAssertNil(backoff.remaining("a", at: now))
        XCTAssertNil(backoff.entries["a"])
        backoff.record("a", status: .unavailable, at: now)
        XCTAssertEqual(backoff.remaining("a", at: now), 20)
        XCTAssertEqual(backoff.remaining("a", at: now.addingTimeInterval(19.1)), 1)
        XCTAssertNil(backoff.remaining("a", at: now.addingTimeInterval(20)))
        backoff.record("a", status: .stale, at: now)
        XCTAssertNil(backoff.entries["a"])
    }

    func testAuthenticationAndClientRefreshUseCapWhileRetryAfterCanExtendIt() {
        var backoff = RefreshBackoff()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        backoff.record("login", status: .needsAuth, at: now)
        backoff.record("client", status: .awaitingClientRefresh, at: now)
        XCTAssertEqual(backoff.remaining("login", at: now), 600)
        XCTAssertEqual(backoff.remaining("client", at: now), 600)
        backoff.record("limited", status: .unavailable, error: .rateLimited(retryAfter: 93), at: now)
        XCTAssertEqual(backoff.remaining("limited", at: now), 93)
        backoff.record("long-limit", status: .unavailable, error: .rateLimited(retryAfter: 900), at: now)
        XCTAssertEqual(backoff.remaining("long-limit", at: now), 900)
        backoff.record("short-limit", status: .unavailable, error: .rateLimited(retryAfter: 2), at: now)
        XCTAssertEqual(backoff.remaining("short-limit", at: now), 20)
        XCTAssertNil(backoff.remaining("unrelated", at: now))
    }

    func testRetryAfterBackoffNeverExceedsOneDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for delay in [86_400.0, 86_401, 1e100, Double.greatestFiniteMagnitude] {
            var backoff = RefreshBackoff()
            backoff.record("limited", status: .unavailable, error: .rateLimited(retryAfter: delay), at: now)
            XCTAssertEqual(backoff.remaining("limited", at: now), 86_400, "delay=\(delay)")
            XCTAssertTrue(backoff.shouldRefresh("limited", at: now.addingTimeInterval(86_400), bypassBackoff: false))
        }
    }

    func testConfigurationFailuresHaveNoRetryDeadlineAndCannotBeBypassed() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for (status, error): (ReadingStatus, ProviderError?) in [(.invalidConfiguration, nil), (.unavailable, .invalidConfiguration)] {
            var backoff = RefreshBackoff()
            backoff.record("a", status: .unavailable, at: now)
            backoff.record("a", status: status, error: error, at: now)
            XCTAssertNotNil(backoff.entries["a"])
            XCTAssertNil(backoff.remaining("a", at: now))
            for bypass in [false, true] {
                XCTAssertFalse(backoff.shouldRefresh("a", at: now.addingTimeInterval(86_400), bypassBackoff: bypass))
                XCTAssertTrue(backoff.shouldRefresh("changed", at: now, bypassBackoff: bypass))
            }
            backoff.reset("a")
            XCTAssertTrue(backoff.shouldRefresh("a", at: now, bypassBackoff: false))
        }
    }

    func testSuccessfulStatusWithFailureDirectiveKeepsBackoff() {
        var backoff = RefreshBackoff()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        backoff.record("a", status: .unavailable, at: now)
        backoff.record("a", status: .stale, error: .rateLimited(retryAfter: 120), at: now)
        XCTAssertEqual(backoff.entries["a"]?.failures, 2)
        XCTAssertEqual(backoff.remaining("a", at: now), 120)
        backoff.record("a", status: .connected, error: .unavailable, at: now)
        XCTAssertEqual(backoff.entries["a"]?.failures, 3)
        backoff.record("a", status: .stale, at: now)
        XCTAssertNil(backoff.entries["a"])
    }

    func testHTTPRetryAfterParsesDeltaAndHTTPDateWithoutNetwork() throws {
        let now = Date(timeIntervalSince1970: 1_445_412_480)
        func response(_ value: String) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://synthetic.invalid/quota")!,
                statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": value]))
        }
        XCTAssertEqual(BoundedHTTPReader.retryAfter(try response("37"), now: now), 37)
        XCTAssertEqual(BoundedHTTPReader.retryAfter(try response("0"), now: now), 0)
        XCTAssertEqual(BoundedHTTPReader.retryAfter(try response("00900"), now: now), 900)
        for value in ["86400", "86401", String(repeating: "9", count: 128), "Thu, 31 Dec 2099 23:59:59 GMT"] {
            XCTAssertEqual(BoundedHTTPReader.retryAfter(try response(value), now: now), 86_400, value)
        }
        XCTAssertEqual(BoundedHTTPReader.retryAfter(try response("Wed, 21 Oct 2015 07:29:00 GMT"), now: now), 60)
        XCTAssertEqual(BoundedHTTPReader.retryAfter(try response("Wed, 21 Oct 2015 07:27:00 GMT"), now: now), 0)
        for value in ["invalid", "-5", "inf", "NaN", "1.5", "1e3", "+37", "٣٧",
                      "Wed, 21 Oct 2015 07:29:00 GMT" + String(repeating: " ", count: 100),
                      String(repeating: "1", count: 129)] {
            XCTAssertNil(BoundedHTTPReader.retryAfter(try response(value), now: now), value)
        }
    }

    @MainActor
    func testPeriodicRefreshSkipsOnlyFailedSourceRetainsReadingAndManualBypasses() async throws {
        let fixture = try Fixture(accountCount: 2)
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.failure(.unavailable), .success(fixture.document)],
                                           "/b": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let account = fixture.accounts[0]
        let old = AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: Date(),
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 64)])
        store.readings = [account.id: old]
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 64)
        XCTAssertTrue(store.readings[account.id]?.detail.contains("暂停重试") == true)
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let afterTimer = await probe.counts()
        XCTAssertEqual(afterTimer["/a"], 1)
        XCTAssertEqual(afterTimer["/b"], 2)
        await store.refreshScheduler.refresh(bypassBackoff: true)
        let afterManual = await probe.counts()
        XCTAssertEqual(afterManual["/a"], 2)
        XCTAssertEqual(afterManual["/b"], 3)
        XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(account)])
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 77)
        XCTAssertFalse(store.readings[account.id]?.detail.contains("暂停重试") == true)
    }

    @MainActor
    func testBackoffIsNotRestoredFromPersistedState() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.failure(.unavailable), .success(fixture.document)]])
        let first = fixture.store(probe)
        await first.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertFalse(first.refreshScheduler.backoff.entries.isEmpty)
        first.stop()
        let restored = fixture.store(probe)
        defer { restored.stop() }
        XCTAssertTrue(restored.refreshScheduler.backoff.entries.isEmpty)
        await restored.refreshScheduler.refresh(bypassBackoff: false)
        let counts = await probe.counts()
        XCTAssertEqual(counts["/a"], 2)
        XCTAssertEqual(restored.readings[fixture.accounts[0].id]?.status, .connected)
    }

    @MainActor
    func testConfigurationFailureSkipsRefreshUntilConnectionChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.failure(.invalidConfiguration)], "/b": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let account = fixture.accounts[0]
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let checkedAt = try XCTUnwrap(store.readings[account.id]?.checkedAt)
        for bypass in [false, true] { await store.refreshScheduler.refresh(bypassBackoff: bypass) }
        let counts = await probe.counts()
        XCTAssertEqual(counts["/a"], 1)
        XCTAssertEqual(store.readings[account.id]?.checkedAt, checkedAt)
        XCTAssertEqual(store.readings[account.id]?.status, .invalidConfiguration)
        XCTAssertEqual(store.readings[account.id]?.detail, ProviderError.invalidConfiguration.message)
        XCTAssertNil(store.refreshScheduler.remainingBackoff(for: account, at: store.now))
        store.accounts[0].location = "https://synthetic.invalid/b"
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let afterEdit = await probe.counts()
        XCTAssertEqual(afterEdit["/b"], 1)
        XCTAssertEqual(store.readings[account.id]?.status, .connected)
    }

    @MainActor
    func testSharedSourceConfigurationFailureSkipsDiscoveryUntilConnectionChanges() async throws {
        let fixture = try SourceFixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/fixed": [.success(try fixture.document([row("known")]))]])
        let store = fixture.store(probe)
        defer { store.stop() }
        store.snapshotSources[0].discoversAccounts = true
        var hookCalls = 0
        store.beforeSourceRefresh = { _ in
            hookCalls += 1
            return hookCalls == 1 ? .invalidConfiguration : nil
        }
        let account = fixture.accounts[0]
        // An account delay must not obscure its source's configuration error.
        store.refreshScheduler.backoff.record(store.refreshScheduler.refreshSourceKey(account), status: .unavailable, at: Date())
        await store.refreshScheduler.refresh(bypassBackoff: true)
        let checkedAt = try XCTUnwrap(store.readings[account.id]?.checkedAt)
        for bypass in [false, true] { await store.refreshScheduler.refresh(bypassBackoff: bypass) }
        XCTAssertEqual(hookCalls, 1)
        XCTAssertEqual(store.readings[account.id]?.checkedAt, checkedAt)
        XCTAssertEqual(store.readings[account.id]?.status, .invalidConfiguration)
        XCTAssertEqual(store.readings[account.id]?.detail, ProviderError.invalidConfiguration.message)
        let beforeEdit = await probe.counts()
        XCTAssertTrue(beforeEdit.isEmpty)
        store.refreshScheduler.backoff.reset(store.refreshScheduler.refreshSourceKey(account))
        store.snapshotSources[0].connection.location = "https://synthetic.invalid/fixed"
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(hookCalls, 2)
        let afterEdit = await probe.counts()
        XCTAssertEqual(afterEdit["/fixed"], 1)
        XCTAssertEqual(store.readings[account.id]?.status, .connected)
    }

    @MainActor
    func testOverlappingRefreshRequestsCoalesceIntoExactlyOneFollowUp() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]], gateFirst: true)
        let store = fixture.store(probe)
        defer { store.stop() }
        let running = Task { await store.refreshScheduler.refresh(bypassBackoff: false) }
        await probe.waitUntilStarted()
        for _ in 0..<12 { await store.refreshScheduler.refresh(bypassBackoff: false) }
        await probe.release()
        await running.value
        let counts = await probe.counts()
        XCTAssertEqual(counts["/a"], 2)
        XCTAssertFalse(store.isRefreshing)
    }

    @MainActor
    func testUnscheduledRequestDuringScheduledRefreshStillFetchesRecentAccounts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]], gateFirst: true)
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        let running = Task { await scheduler.refresh(bypassBackoff: false, scheduled: true) }
        await probe.waitUntilStarted()
        for scheduled in [true, false, true] {
            await scheduler.refresh(bypassBackoff: false, scheduled: scheduled)
        }
        await probe.release()
        await running.value
        let counts = await probe.counts()
        XCTAssertEqual(counts["/a"], 2)
    }

    @MainActor
    func testScheduledRequestDuringUnscheduledRefreshDoesNotRefetchRecentAccounts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]], gateFirst: true)
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        let running = Task { await scheduler.refresh(bypassBackoff: false) }
        await probe.waitUntilStarted()
        await scheduler.refresh(bypassBackoff: false, scheduled: true)
        await probe.release()
        await running.value
        let counts = await probe.counts()
        XCTAssertEqual(counts["/a"], 1)
    }

    @MainActor
    func testWakeDoesNotArmCatchUpPollBeforeImmediateRefreshFinishes() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        var instant = Date()
        scheduler.now = { instant }
        scheduler.start()
        await scheduler.refresh()
        scheduler.pauseForIdle()
        instant = instant.addingTimeInterval(61)
        var rounds = 0
        store.beforeRefresh = {
            rounds += 1
            XCTAssertNil(scheduler.diagnosticsPollingState.nextPollIn)
            scheduler.schedulePoll()
            XCTAssertNil(scheduler.diagnosticsPollingState.nextPollIn)
        }
        await scheduler.resumeFromIdle()
        XCTAssertEqual(rounds, 1)
        XCTAssertGreaterThan(try XCTUnwrap(scheduler.diagnosticsPollingState.nextPollIn), 9)
    }

    @MainActor
    func testVisibilityRefreshWaitsToArmPollAndPopoverDefersCatchUpTimer() async throws {
        for refreshIfNeeded in [true, false] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
            let store = fixture.store(probe)
            defer { store.stop() }
            let scheduler = store.refreshScheduler
            var instant = Date()
            scheduler.now = { instant }
            scheduler.start()
            await scheduler.refresh()
            instant = instant.addingTimeInterval(61)
            var rounds = 0
            let finished = expectation(description: "visibility refresh finished")
            store.beforeRefresh = {
                rounds += 1
                XCTAssertNil(scheduler.diagnosticsPollingState.nextPollIn)
                finished.fulfill()
            }
            // No reading makes the visibility refresh necessary.
            store.readings = [:]
            scheduler.setVisibility(panel: true, refreshIfNeeded: refreshIfNeeded)
            if !refreshIfNeeded {
                XCTAssertGreaterThan(try XCTUnwrap(scheduler.diagnosticsPollingState.nextPollIn), 9)
                await scheduler.refresh()
            }
            await fulfillment(of: [finished], timeout: 2)
            for _ in 0..<1000 where store.isRefreshing { await Task.yield() }
            XCTAssertEqual(rounds, 1)
        }
    }

    @MainActor
    func testPopoverVisibilityKeepsRemainingDelayOfPollThatIsNotYetDue() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        var instant = Date()
        scheduler.now = { instant }
        scheduler.start()
        await scheduler.refresh(bypassBackoff: false, scheduled: true)
        instant = instant.addingTimeInterval(6)
        scheduler.setVisibility(panel: true, refreshIfNeeded: false)
        let next = try XCTUnwrap(scheduler.diagnosticsPollingState.nextPollIn)
        XCTAssertLessThan(next, 5)
    }

    @MainActor
    func testVisibilityRefreshQueuedBeforeSleepDoesNotRunWhilePaused() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        scheduler.start()
        store.readings = [:]
        var rounds = 0
        store.beforeRefresh = { rounds += 1 }
        scheduler.setVisibility(window: true)
        scheduler.pauseForIdle()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rounds, 0)
        scheduler.setVisibility(window: false)
        scheduler.setVisibility(window: true)
        for _ in 0..<1000 where rounds == 0 { await Task.yield() }
        XCTAssertEqual(rounds, 0, "paused scheduler must not refresh on visibility")
    }

    @MainActor
    func testSmallBackwardClockChangeDoesNotStretchNextPoll() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        var instant = Date()
        scheduler.now = { instant }
        scheduler.start()
        await scheduler.refresh(bypassBackoff: false, scheduled: true)
        instant = instant.addingTimeInterval(-30)
        scheduler.schedulePoll()
        let next = try XCTUnwrap(scheduler.diagnosticsPollingState.nextPollIn)
        XCTAssertLessThanOrEqual(next, store.refreshSeconds + 0.5)
    }

    @MainActor
    func testBackwardClockChangeMakesPollDueAndRebasesNextTimer() async throws {
        for scheduleBeforeRefresh in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
            let store = fixture.store(probe)
            defer { store.stop() }
            let scheduler = store.refreshScheduler
            var instant = Date().addingTimeInterval(7200)
            scheduler.now = { instant }
            scheduler.start()
            await scheduler.refresh(bypassBackoff: false, scheduled: true)
            instant = instant.addingTimeInterval(-7200)
            if scheduleBeforeRefresh {
                scheduler.schedulePoll()
                XCTAssertLessThan(try XCTUnwrap(scheduler.diagnosticsPollingState.nextPollIn), 1)
            }
            await scheduler.refresh(bypassBackoff: false, scheduled: true)
            var counts = await probe.counts()
            XCTAssertEqual(counts["/a"], 2)
            XCTAssertGreaterThan(try XCTUnwrap(scheduler.diagnosticsPollingState.nextPollIn), 9)
            XCTAssertLessThan(try XCTUnwrap(scheduler.diagnosticsPollingState.nextPollIn), 11)
            await scheduler.refresh(bypassBackoff: false, scheduled: true)
            counts = await probe.counts()
            XCTAssertEqual(counts["/a"], 2)
        }
    }

    @MainActor
    func testQueuedManualBypassSurvivesLaterTimerRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.failure(.unavailable), .success(fixture.document)]], gateFirst: true)
        let store = fixture.store(probe)
        defer { store.stop() }
        let running = Task { await store.refreshScheduler.refresh(bypassBackoff: false) }
        await probe.waitUntilStarted()
        await store.refreshScheduler.refresh(bypassBackoff: false)
        await store.refreshScheduler.refresh(bypassBackoff: true)
        await store.refreshScheduler.refresh(bypassBackoff: false)
        await probe.release()
        await running.value
        let counts = await probe.counts()
        XCTAssertEqual(counts["/a"], 2, "The queued user request must bypass the first run's new failure delay.")
        XCTAssertEqual(store.readings[fixture.accounts[0].id]?.status, .connected)
        XCTAssertTrue(store.refreshScheduler.backoff.entries.isEmpty)
    }

    @MainActor
    func testAuthenticationBackoffDoesNotPauseHealthySharedSourceSibling() async throws {
        let fixture = try SourceFixture(ids: ["login", "healthy"])
        defer { fixture.remove() }
        let first = try fixture.document([row("login", status: "needsAuth"), row("healthy", percent: 77)])
        let second = try fixture.document([row("login", percent: 88), row("healthy", percent: 42)])
        let probe = FetchProbe(responses: ["/source": [.success(first), .success(second)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let login = fixture.accounts[0], healthy = fixture.accounts[1]
        XCTAssertEqual(store.refreshScheduler.backoff.remaining(store.refreshScheduler.refreshSourceKey(login), at: store.now), 600)
        XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(fixture.source)])
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let counts = await probe.counts()
        XCTAssertEqual(counts["/source"], 2)
        XCTAssertEqual(store.readings[login.id]?.status, .needsAuth)
        XCTAssertEqual(store.readings[healthy.id]?.windows.first?.remainingPercent, 42)
        await store.refreshScheduler.refresh(bypassBackoff: true)
        XCTAssertEqual(store.readings[login.id]?.status, .connected)
        XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(login)])
    }

    @MainActor
    func testSnapshotRowRetryAtIsHonoredForStandaloneAndSubscribedAccounts() async throws {
        for subscribed in [false, true] {
            let fixture = try SourceFixture()
            defer { fixture.remove() }
            let deadline = Date().addingTimeInterval(120)
            let limited = row("known", status: "unavailable", extras: ["reason": "rate_limited", "retryAt": deadline.timeIntervalSince1970])
            let data: Data
            if subscribed { data = try fixture.document([limited]) }
            else { data = try JSONSerialization.data(withJSONObject: limited) }
            let probe = FetchProbe(responses: ["/source": [.success(data)]])
            let store = fixture.store(probe)
            defer { store.stop() }
            if !subscribed {
                store.snapshotSources = []
                store.accounts[0].snapshotSourceID = nil
            }
            let account = store.accounts[0]
            await store.refreshScheduler.refresh(bypassBackoff: false)
            let delay = try XCTUnwrap(store.refreshScheduler.backoff.remaining(store.refreshScheduler.refreshSourceKey(account), at: store.now))
            XCTAssertGreaterThanOrEqual(delay, 118)
            XCTAssertLessThanOrEqual(delay, 120)
            await store.refreshScheduler.refresh(bypassBackoff: false)
            let counts = await probe.counts()
            XCTAssertEqual(counts["/source"], 1)
        }
    }

    @MainActor
    func testStaleRateLimitedRowsRetainRetryDeadline() async throws {
        let fixture = try SourceFixture()
        defer { fixture.remove() }
        let deadline = Date().addingTimeInterval(120)
        let limited = row("known", status: "stale", extras: ["reason": "rate_limited", "retryAt": deadline.timeIntervalSince1970])
        let probe = FetchProbe(responses: ["/source": [.success(try fixture.document([limited]))]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let account = fixture.accounts[0]
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[account.id]?.status, .stale)
        let delay = try XCTUnwrap(store.refreshScheduler.backoff.remaining(store.refreshScheduler.refreshSourceKey(account), at: store.now))
        XCTAssertGreaterThanOrEqual(delay, 118)
        XCTAssertLessThanOrEqual(delay, 120)
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let counts = await probe.counts()
        XCTAssertEqual(counts["/source"], 1)
    }

    @MainActor
    func testMissingCatalogAccountBacksOffIndependentlyAndManualRefreshRecovers() async throws {
        let fixture = try SourceFixture(ids: ["missing", "healthy"])
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/source": [
            .success(try fixture.document([row("healthy")])),
            .success(try fixture.document([row("healthy", percent: 42)])),
            .success(try fixture.document([row("missing", percent: 88), row("healthy")]))]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let missing = fixture.accounts[0], healthy = fixture.accounts[1]
        let sourceKey = store.refreshScheduler.refreshSourceKey(fixture.source)
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let checkedAt = store.readings[missing.id]?.checkedAt
        XCTAssertEqual(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(missing)]?.failures, 1)
        XCTAssertNil(store.refreshScheduler.backoff.entries[sourceKey])
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[missing.id]?.checkedAt, checkedAt)
        XCTAssertEqual(store.readings[healthy.id]?.windows.first?.remainingPercent, 42)
        XCTAssertEqual(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(missing)]?.failures, 1)
        await store.refreshScheduler.refresh(bypassBackoff: true)
        XCTAssertEqual(store.readings[missing.id]?.windows.first?.remainingPercent, 88)
        XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(missing)])
        XCTAssertNil(store.refreshScheduler.backoff.entries[sourceKey])
    }

    @MainActor
    func testLargeCatalogApplicationKeepsSourceSlotsBackoffDisabledAndIdentityBehavior() async throws {
        let ids = (0..<500).map { "slot-\($0)" }
        let fixture = try SourceFixture(ids: ids)
        defer { fixture.remove() }
        var otherConnection = fixture.source.connection
        otherConnection.id = UUID()
        otherConnection.location = "https://synthetic.invalid/other"
        let otherSource = SnapshotSource(connection: otherConnection, discoversAccounts: false)
        let otherAccounts = ids.map { id in
            var account = otherConnection
            account.id = UUID(); account.sourceAccountID = id; account.snapshotSourceID = otherSource.id
            return account
        }
        func extras(_ index: Int, source: Int) -> [String: Any] {
            var result: [String: Any] = ["displayOrder": ["version": 1, "providerKey": "openai", "providerWeight": 100,
                "accountWeight": source * 1_000 + index]]
            if index >= 496 && index != 498 {
                result["identity"] = ["provider": "fixture", "accountID": "shared-\(index)"]
            }
            return result
        }
        let firstRows = (0..<500).filter { $0 != 498 }.map {
            row(ids[$0], percent: Double($0 % 40), extras: extras($0, source: 0))
        }
        let otherRows = (0..<500).map {
            row(ids[$0], percent: Double(50 + $0 % 40), extras: extras($0, source: 1))
        }
        let probe = FetchProbe(responses: ["/source": [.success(try fixture.document(firstRows))],
            "/other": [.success(try fixture.document(otherRows))]])
        let store = fixture.store(probe)
        defer { store.stop() }
        store.snapshotSources.append(otherSource)
        store.accounts += otherAccounts
        store.accounts[497].enabled = false
        let held = store.accounts[496], disabled = store.accounts[497], missing = store.accounts[498]
        for account in [held, disabled] {
            var previous = AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: Date(),
                windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 91)])
            previous.identityKey = AccountIdentity.verifiedKey(provider: "fixture", accountID: "shared-\(account.sourceAccountID.suffix(3))")
            store.setReading(previous, for: account)
        }
        let heldKey = store.refreshScheduler.refreshSourceKey(held)
        store.refreshScheduler.backoff.record(heldKey, status: .unavailable, at: Date())
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.accounts.count, 1_000)
        for index in 0..<496 {
            XCTAssertEqual(store.readings[fixture.accounts[index].id]?.windows.first?.remainingPercent, Double(index % 40))
            XCTAssertEqual(store.readings[otherAccounts[index].id]?.windows.first?.remainingPercent, Double(50 + index % 40))
            XCTAssertEqual(store.accounts[500 + index].displayOrder?.accountWeight, 1_000 + index)
        }
        XCTAssertEqual(store.readings[held.id]?.windows.first?.remainingPercent, 91)
        XCTAssertEqual(store.readings[disabled.id]?.windows.first?.remainingPercent, 91)
        XCTAssertEqual(store.readings[otherAccounts[496].id]?.reason, "duplicate", "Skipped enabled identities still reserve their identity")
        XCTAssertEqual(store.readings[otherAccounts[497].id]?.status, .connected, "Disabled identities do not reserve their identity")
        XCTAssertEqual(store.readings[fixture.accounts[499].id]?.status, .connected)
        XCTAssertEqual(store.readings[otherAccounts[499].id]?.reason, "duplicate", "The first refreshed account keeps a duplicated identity")
        XCTAssertEqual(store.readings[missing.id]?.status, .unavailable)
        XCTAssertEqual(store.readings[otherAccounts[498].id]?.status, .connected, "A same-named slot in another source cannot fill the missing row")
        let missingKey = store.refreshScheduler.refreshSourceKey(missing)
        XCTAssertEqual(store.refreshScheduler.backoff.entries[missingKey]?.failures, 1)
        XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(fixture.source)])
        let missingCheckedAt = store.readings[missing.id]?.checkedAt
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[missing.id]?.checkedAt, missingCheckedAt)
        XCTAssertEqual(store.refreshScheduler.backoff.entries[missingKey]?.failures, 1)
        let counts = await probe.counts()
        XCTAssertEqual(counts["/source"], 2)
        XCTAssertEqual(counts["/other"], 2)
    }

    @MainActor
    func testSharedTransportFailureOnlyRecordsSourceBackoff() async throws {
        let fixture = try SourceFixture(ids: ["first", "second"])
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/source": [.failure(.unavailable)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let sourceKey = store.refreshScheduler.refreshSourceKey(fixture.source)
        XCTAssertEqual(store.refreshScheduler.backoff.entries[sourceKey]?.failures, 1)
        for account in fixture.accounts {
            XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(account)])
        }
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let counts = await probe.counts()
        XCTAssertEqual(counts["/source"], 1)
    }

    @MainActor
    func testSkippedEnabledAccountStillParticipatesInDuplicateIdentityChecks() async throws {
        let fixture = try Fixture(accountCount: 2)
        defer { fixture.remove() }
        let data = try JSONSerialization.data(withJSONObject: row("synthetic", extras: ["identity": ["provider": "fixture", "accountID": "same"]]))
        let probe = FetchProbe(responses: ["/b": [.success(data)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let held = fixture.accounts[0], fresh = fixture.accounts[1]
        var old = AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: Date(),
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 64)])
        old.identityKey = AccountIdentity.verifiedKey(provider: "fixture", accountID: "same")
        store.readings = [held.id: old]
        store.refreshScheduler.backoff.record(store.refreshScheduler.refreshSourceKey(held), status: .unavailable, at: Date())
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let counts = await probe.counts()
        XCTAssertNil(counts["/a"])
        XCTAssertEqual(counts["/b"], 1)
        XCTAssertEqual(store.readings[held.id]?.windows.first?.remainingPercent, 64)
        XCTAssertEqual(store.readings[fresh.id]?.status, .notConfigured)
        XCTAssertEqual(store.readings[fresh.id]?.reason, "duplicate")
    }

    @MainActor
    func testSourceHookRunsOnlyForEligibleDiscoveryAndHonorsTransportBackoff() async throws {
        let fixture = try SourceFixture(enabled: false)
        defer { fixture.remove() }
        let data = try fixture.document([row("known"), row("new")])
        let probe = FetchProbe(responses: ["/source": [.success(data)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        var hookCalls = 0
        store.beforeSourceRefresh = { id in
            XCTAssertEqual(id, fixture.source.id)
            hookCalls += 1
            return hookCalls == 1 ? .rateLimited(retryAfter: 70) : nil
        }
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(hookCalls, 0)
        store.snapshotSources[0].discoversAccounts = true
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(hookCalls, 1)
        let delayed = try XCTUnwrap(store.refreshScheduler.backoff.remaining(store.refreshScheduler.refreshSourceKey(fixture.source), at: store.now))
        XCTAssertGreaterThanOrEqual(delayed, 68)
        XCTAssertLessThanOrEqual(delayed, 70)
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(hookCalls, 1)
        let beforeManual = await probe.counts()
        XCTAssertNil(beforeManual["/source"])
        await store.refreshScheduler.refresh(bypassBackoff: true)
        XCTAssertEqual(hookCalls, 2)
        let afterManual = await probe.counts()
        XCTAssertEqual(afterManual["/source"], 1)
        XCTAssertNil(store.readings[fixture.accounts[0].id])
        XCTAssertTrue(store.accounts.contains { $0.sourceAccountID == "new" && $0.enabled })
        XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(fixture.source)])
    }

    @MainActor
    func testSourceHookFailureKeepsReadingAndPreventsStaleFileSuccessFromClearingBackoff() async throws {
        let fixture = try SourceFixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/source": [.success(try fixture.document([row("known")]))]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let account = fixture.accounts[0]
        store.readings = [account.id: AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: Date(),
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 64)])]
        var hookCalls = 0
        store.beforeSourceRefresh = { _ in hookCalls += 1; return hookCalls == 1 ? .unavailable : nil }
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 64)
        XCTAssertTrue(store.readings[account.id]?.detail.contains("暂停重试") == true)
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(hookCalls, 1)
        let afterFailure = await probe.counts()
        XCTAssertNil(afterFailure["/source"])
        await store.refreshScheduler.refresh(bypassBackoff: true)
        XCTAssertEqual(hookCalls, 2)
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 77)
        XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(fixture.source)])
    }

    @MainActor
    func testSourceHookCanReauthorizeBeforeItsCatalogReadStarts() async throws {
        let fixture = try SourceFixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/source": [.success(try fixture.document([row("known")]))]])
        let store = fixture.store(probe)
        defer { store.stop() }
        store.accountRegistry.setQuotaSourceAuthorization(fixture.source.id, allowed: false)
        store.beforeSourceRefresh = { id in
            store.accountRegistry.setQuotaSourceAuthorization(id, allowed: true)
            return nil
        }
        await store.refreshScheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[fixture.accounts[0].id]?.status, .connected)
        XCTAssertEqual(store.readings[fixture.accounts[0].id]?.windows.first?.remainingPercent, 77)
    }

    @MainActor
    func testDisablingDuringSourceHookPreventsFollowingProviderRead() async throws {
        let fixture = try SourceFixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/source": [.success(try fixture.document([row("known")]))]])
        let store = fixture.store(probe)
        defer { store.stop() }
        store.beforeSourceRefresh = { _ in
            store.accountRegistry.setAccountEnabled(fixture.accounts[0], enabled: false)
            return nil
        }
        await store.refreshScheduler.refresh(bypassBackoff: false)
        let counts = await probe.counts()
        XCTAssertNil(counts["/source"])
        XCTAssertFalse(store.accounts[0].enabled)
    }

    @MainActor
    func testRefreshRoundWritesReadingCacheOnceForMultipleAccounts() async throws {
        let fixture = try Fixture(accountCount: 2)
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)], "/b": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let before = store.persistence.writeCounts["reading-cache.json", default: 0]
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.persistence.writeCounts["reading-cache.json", default: 0] - before, 1)
        XCTAssertEqual(store.readings.count, 2)
    }

    @MainActor
    func testHiddenDirectPollingBacksOffWhileJSONKeepsCadenceAndVisibilityRefreshesOldData() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        let direct = AccountConfig(provider: .claude, name: "Fixture", method: .localFile, location: "/tmp/missing-" + UUID().uuidString)
        let ssh = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotSSH, location: "/tmp/quota.json", sshHost: "synthetic")
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 60)
        XCTAssertEqual(scheduler.pollingInterval(for: ssh), 60)
        XCTAssertEqual(scheduler.pollingInterval(for: fixture.accounts[0]), 10)
        store.accounts.append(direct)
        await scheduler.refresh(bypassBackoff: false, scheduled: true)
        let checkedAt = store.readings[direct.id]?.checkedAt
        scheduler.backoff.reset(scheduler.refreshSourceKey(direct))
        await scheduler.refresh(bypassBackoff: false, scheduled: true)
        XCTAssertEqual(store.readings[direct.id]?.checkedAt, checkedAt)
        var rounds = 0
        store.beforeRefresh = { rounds += 1 }
        scheduler.setVisibility(window: true)
        for _ in 0..<100 where rounds == 0 { await Task.yield() }
        XCTAssertEqual(rounds, 1)
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 10)
        scheduler.setVisibility(panel: true, window: false)
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 10)
        scheduler.setVisibility(panel: false)
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 60)
        store.updateRefreshInterval(120)
        XCTAssertEqual(scheduler.pollingInterval(for: fixture.accounts[0]), 120)
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 120)
        scheduler.setVisibility(panel: true, refreshIfNeeded: false)
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 120)
    }

    @MainActor
    func testWakeNotificationsResumeTimersAndCoalesceIntoOneRefresh() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let scheduler = store.refreshScheduler
        scheduler.start()
        XCTAssertEqual(scheduler.activeTimerCount, 2)
        scheduler.pauseForIdle()
        scheduler.pauseForIdle()
        XCTAssertEqual(scheduler.activeTimerCount, 0)
        await scheduler.resumeFromIdle()
        await scheduler.resumeFromIdle()
        await scheduler.resumeFromIdle()
        XCTAssertEqual(scheduler.activeTimerCount, 2)
        let counts = await probe.counts()
        XCTAssertEqual(counts["/a"], 1)
        scheduler.pauseForIdle()
        scheduler.stop()
        await scheduler.resumeFromIdle()
        XCTAssertEqual(scheduler.activeTimerCount, 0)
    }

    @MainActor
    func testLaunchRefreshWaitsForRestoreAndSkipsObsoleteLocalProfile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: ["/a": [.success(fixture.document)]])
        let store = fixture.store(probe)
        defer { store.stop() }
        let directory = fixture.root.appendingPathComponent("Profile")
        store.initialRestoreTask = Task { @MainActor in
            await Task.yield()
            store.reloadProfile(StoreProfile(directory: directory, defaults: UserDefaults(suiteName: fixture.suite)!))
            await store.refreshScheduler.refresh()
        }
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.directory, directory)
        XCTAssertNotNil(store.lastRefresh)
        let counts = await probe.counts()
        XCTAssertNil(counts["/a"])
    }

    @MainActor
    func testFullDayWaitingEscalatesThroughRefreshAndRetainsStartAcrossRounds() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let probe = FetchProbe(responses: [:])
        let store = fixture.store(probe)
        defer { store.stop() }
        let account = AccountConfig(provider: .codex, name: "Fixture", method: .keychain, location: "synthetic-" + UUID().uuidString)
        store.accounts = [account]
        let since = Date().addingTimeInterval(-86_400)
        var waiting = AccountReading(status: .awaitingClientRefresh, checkedAt: since, lastSuccessAt: nil)
        waiting.awaitingClientRefreshSince = since
        store.setReading(waiting, for: account)
        // The provider's retryable wait is returned from a credential with no refresh token.
        let client = ProviderClient(credentialReader: { _, _ in Data(#"{"tokens":{"access_token":"synthetic-token"}}"#.utf8) },
            credentialKeychain: OAuthFakeKeychain(), httpReader: { _ in throw ProviderError.unauthorized })
        let other = AppStore(directory: fixture.root, client: client, startTimers: false, defaults: UserDefaults(suiteName: fixture.suite)!)
        defer { other.stop() }
        other.accounts = [account]
        other.setReading(waiting, for: account)
        await other.refreshScheduler.refresh()
        XCTAssertEqual(other.readings[account.id]?.status, .needsAuth)
        XCTAssertEqual(other.readings[account.id]?.awaitingClientRefreshSince, since)
    }

    private func row(_ id: String, status: String = "connected", percent: Double = 77, extras: [String: Any] = [:]) -> [String: Any] {
        var result: [String: Any] = ["id": id, "product": "codex", "status": status,
            "lastSuccessAt": Date().timeIntervalSince1970,
            "windows": [["id": "week", "label": "每周", "remainingPercent": percent]]]
        result.merge(extras) { _, new in new }
        return result
    }

    @MainActor
    private final class SourceFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.SharedRefreshScheduler." + UUID().uuidString
        let source: SnapshotSource
        let accounts: [AccountConfig]
        init(ids: [String] = ["known"], enabled: Bool = true) throws {
            let connection = AccountConfig(provider: .snapshot, name: "Synthetic source", method: .snapshotURL,
                                           location: "https://synthetic.invalid/source")
            source = SnapshotSource(connection: connection, discoversAccounts: false)
            accounts = ids.map { id in
                var child = connection
                child.id = UUID(); child.sourceAccountID = id; child.snapshotSourceID = connection.id
                child.enabled = enabled
                return child
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(accounts).write(to: root.appendingPathComponent("accounts.json"))
            try JSONEncoder().encode([source]).write(to: root.appendingPathComponent("snapshot-sources.json"))
        }
        func document(_ rows: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "collectedAt": Date().timeIntervalSince1970, "accounts": rows])
        }
        func store(_ probe: FetchProbe) -> AppStore {
            let client = ProviderClient(credentialReader: { _, _ in throw ProviderError.needsAuth },
                httpReader: { request in try await probe.read(request) },
                sshReader: { _ in XCTFail("No SSH reads expected"); throw ProviderError.unavailable })
            return AppStore(directory: root, client: client, startTimers: false, defaults: UserDefaults(suiteName: suite)!)
        }
        func remove() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.RefreshScheduler." + UUID().uuidString
        let accounts: [AccountConfig]
        let document: Data
        init(accountCount: Int = 1) throws {
            accounts = (0..<accountCount).map { index in
                AccountConfig(provider: .snapshot, name: "Synthetic \(index)", method: .snapshotURL,
                              location: "https://synthetic.invalid/" + (index == 0 ? "a" : "b"))
            }
            let timestamp = Date().timeIntervalSince1970
            document = try JSONSerialization.data(withJSONObject: ["id": "synthetic", "status": "connected",
                "lastSuccessAt": timestamp, "collectedAt": timestamp,
                "windows": [["id": "week", "label": "每周", "remainingPercent": 77]]])
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(accounts).write(to: root.appendingPathComponent("accounts.json"))
        }
        func store(_ probe: FetchProbe) -> AppStore {
            let client = ProviderClient(credentialReader: { _, _ in throw ProviderError.needsAuth },
                httpReader: { request in try await probe.read(request) },
                sshReader: { _ in XCTFail("No SSH reads expected"); throw ProviderError.unavailable })
            return AppStore(directory: root, client: client, startTimers: false, defaults: UserDefaults(suiteName: suite)!)
        }
        func remove() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private actor FetchProbe {
    private let responses: [String: [Result<Data, ProviderError>]]
    private let gateFirst: Bool
    private var requests: [String: Int] = [:]
    private var total = 0
    private var starts: [CheckedContinuation<Void, Never>] = []
    private var pending: CheckedContinuation<Void, Never>?
    init(responses: [String: [Result<Data, ProviderError>]], gateFirst: Bool = false) {
        self.responses = responses; self.gateFirst = gateFirst
    }
    func read(_ request: URLRequest) async throws -> Data {
        let path = request.url?.path ?? ""
        let index = requests[path, default: 0]
        requests[path] = index + 1; total += 1
        starts.forEach { $0.resume() }; starts = []
        if gateFirst && total == 1 { await withCheckedContinuation { pending = $0 } }
        guard let options = responses[path], !options.isEmpty else { throw ProviderError.unavailable }
        return try options[min(index, options.count - 1)].get()
    }
    func waitUntilStarted() async {
        if total > 0 { return }
        await withCheckedContinuation { starts.append($0) }
    }
    func release() { pending?.resume(); pending = nil }
    func counts() -> [String: Int] { requests }
}

private final class LookupVisitCounter {
    var visits = 0
}

private struct CountedLookupSequence<Value>: Sequence {
    let values: [Value]
    let counter: LookupVisitCounter

    func makeIterator() -> AnyIterator<Value> {
        var iterator = values.makeIterator()
        return AnyIterator {
            guard let value = iterator.next() else { return nil }
            counter.visits += 1
            return value
        }
    }
}
