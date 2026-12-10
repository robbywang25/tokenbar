import Foundation
import XCTest
@testable import TokenBar

final class QuotaInsightsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)
    private let account = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: "/fixture.json")
    private func reading(_ percent: Double, at now: Date, reset: Date? = nil) -> AccountReading {
        AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent, resetsAt: reset ?? now.addingTimeInterval(3600))],
            resetHistoryIdentity: "12345678-1234-1234-1234-123456789abc")
    }

    func testReminderRowsMatchAccountsSkipMissingAndPreserveEventOrder() {
        let accounts = (0..<3).map { index in
            AccountConfig(provider: .snapshot, name: "Fixture \(index)", method: .snapshotFile, location: "/fixture.json")
        }
        let events = [reminder("last", accountID: accounts[2].id), reminder("missing", accountID: UUID()),
                      reminder("first", accountID: accounts[0].id), reminder("middle", accountID: accounts[1].id),
                      reminder("last-again", accountID: accounts[2].id)]
        let rows = QuotaInsightRow.make(events: events, accounts: accounts)
        XCTAssertEqual(rows.map(\.event), [events[0], events[2], events[3], events[4]])
        XCTAssertEqual(rows.map(\.id), ["last", "first", "middle", "last-again"])
        XCTAssertEqual(rows.map(\.account.id), [accounts[2].id, accounts[0].id, accounts[1].id, accounts[2].id])
        XCTAssertTrue(QuotaInsightRow.make(events: [], accounts: accounts).isEmpty)
        XCTAssertTrue(QuotaInsightRow.make(events: events, accounts: [AccountConfig]()).isEmpty)
    }

    func testReminderRowsKeepFirstDuplicateAccountAndRebuildForNewAccounts() {
        var duplicate = account
        duplicate.name = "Later duplicate"
        let events = [reminder("first", accountID: account.id), reminder("second", accountID: account.id)]
        XCTAssertEqual(QuotaInsightRow.make(events: events, accounts: [account, duplicate]).map(\.account.name),
                       [account.name, account.name])
        XCTAssertEqual(QuotaInsightRow.make(events: events, accounts: [duplicate]).map(\.account.name),
                       [duplicate.name, duplicate.name])
    }

    func testReminderRowsTraverseAccountsOnceForManyEvents() throws {
        let (accounts, _) = multiWindowFixture(accountCount: 1000, at: now)
        let last = try XCTUnwrap(accounts.last)
        let events = (0..<100).map { reminder("event-\($0)", accountID: last.id) }
        var visits = 0
        let observedAccounts = accounts.lazy.map { account in
            visits += 1
            return account
        }
        let rows = QuotaInsightRow.make(events: events, accounts: observedAccounts)
        XCTAssertEqual(rows.map(\.event), events)
        XCTAssertEqual(rows.map(\.account.id), Array(repeating: last.id, count: events.count))
        XCTAssertLessThanOrEqual(visits, accounts.count, "Build one account index per mapping, independent of event count")
    }

    private func reminder(_ id: String, accountID: UUID) -> QuotaInsightEvent {
        QuotaInsightEvent(id: id, accountID: accountID, identity: "fixture", kind: .low, createdAt: now,
                          remaining: 5, threshold: 10)
    }

    func testLowThresholdsDeduplicateAndRearmOnlyAboveHysteresis() throws {
        var state = QuotaInsightState(); let preferences = QuotaInsightPreferences()
        let reset = now.addingTimeInterval(3600)
        func update(_ percent: Double, _ seconds: Double) {
            let at = now.addingTimeInterval(seconds)
            state.update(accounts: [account], readings: [account.id: reading(percent, at: at, reset: reset)], preferences: preferences, now: at)
        }
        update(8, 0)
        XCTAssertEqual(state.events.count, 1); XCTAssertEqual(state.events[0].threshold, 10)
        update(8, 10); update(11, 20); update(8, 30)
        XCTAssertEqual(state.events.count, 1)
        update(23, 40); update(8, 50)
        XCTAssertEqual(state.events.count, 2)
        XCTAssertEqual(Set(state.events.map(\.id)).count, 2)
        let saved = try JSONDecoder().decode(QuotaInsightState.self, from: JSONEncoder().encode(state))
        state = saved; update(8, 60)
        XCTAssertEqual(state.events.count, 2)
    }

    private func multiWindowFixture(accountCount: Int, at date: Date) -> ([AccountConfig], [UUID: AccountReading]) {
        let accounts = (0..<accountCount).map { index in
            AccountConfig(provider: .snapshot, name: "Fixture \(index)", method: .snapshotFile,
                          location: "/fixture-\(index).json")
        }
        let windows = (0..<16).map { index in
            QuotaWindow(id: "window-\(index)", label: "窗口 \(index)", remainingPercent: 5,
                        resetsAt: date.addingTimeInterval(3600))
        }
        let readings = Dictionary(uniqueKeysWithValues: accounts.map { account in
            (account.id, AccountReading(status: .connected, checkedAt: date, lastSuccessAt: date, windows: windows))
        })
        return (accounts, readings)
    }

    func testMultiAccountWindowEventsDeduplicateAndKeepLatestHundred() throws {
        let (accounts, readings) = multiWindowFixture(accountCount: 10, at: now)
        let preferences = QuotaInsightPreferences()
        var state = QuotaInsightState()
        // Repeated accounts also exercise duplicate candidates within one update.
        state.update(accounts: accounts + accounts, readings: readings, preferences: preferences, now: now)
        XCTAssertEqual(state.events.count, 100)
        XCTAssertEqual(Set(state.events.map(\.id)).count, 100)
        let expectedSlots = accounts.flatMap { account in
            (0..<16).map { "\(account.id)/window-\($0)" }
        }.suffix(100)
        XCTAssertEqual(state.events.map { "\($0.accountID)/\($0.windowID!)" }, Array(expectedSlots))
        let firstEvents = state.events
        state.notified = Set(firstEvents.map(\.id))
        // Existing IDs must seed the local set even when the threshold latch has been cleared.
        state.seen.removeAll()
        state.update(accounts: Array(accounts.suffix(1)), readings: readings, preferences: preferences, now: now)
        let retained = firstEvents.filter { $0.accountID == accounts.last!.id }
        XCTAssertEqual(state.events, retained)
        XCTAssertEqual(state.notified, Set(retained.map(\.id)))

        let later = now.addingTimeInterval(10)
        state.seen.removeAll()
        state.update(accounts: accounts + accounts, readings: readings, preferences: preferences, now: later)
        XCTAssertEqual(state.events.count, 100)
        XCTAssertEqual(Set(state.events.map(\.id)).count, 100)
        XCTAssertTrue(state.events.allSatisfy { $0.createdAt == later && $0.threshold == 10 })
        XCTAssertEqual(state.events.map { "\($0.accountID)/\($0.windowID!)" }, Array(expectedSlots))
        XCTAssertTrue(state.notified.isEmpty)
        try state.validate()
    }

    func testRearmedDuplicateWindowDoesNotEmitTwiceInOneUpdate() throws {
        var low = reading(5, at: now)
        let high = reading(80, at: now)
        // A high duplicate clears the threshold latch before the same low candidate recurs.
        // The ID set must include events appended earlier in this update.
        low.windows = low.windows + high.windows + low.windows
        var state = QuotaInsightState()
        state.update(accounts: [account], readings: [account.id: low], preferences: QuotaInsightPreferences(), now: now)
        XCTAssertEqual(state.events.count, 1)
        XCTAssertEqual(state.events.first?.threshold, 10)
        try state.validate()
    }

    func testEventUpdateScalingPerformance() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKENBAR_PERF"] == "1", "Opt-in performance regression")
        let small = multiWindowFixture(accountCount: 100, at: now)
        let large = multiWindowFixture(accountCount: 1000, at: now)
        let preferences = QuotaInsightPreferences()
        func medianDuration(_ fixture: ([AccountConfig], [UUID: AccountReading])) -> Double {
            var durations: [Double] = []
            for _ in 0..<3 {
                var state = QuotaInsightState()
                let start = ProcessInfo.processInfo.systemUptime
                state.update(accounts: fixture.0, readings: fixture.1, preferences: preferences, now: now)
                durations.append(ProcessInfo.processInfo.systemUptime - start)
                XCTAssertEqual(state.events.count, 100)
                XCTAssertEqual(Set(state.events.map(\.id)).count, 100)
            }
            return durations.sorted()[1]
        }
        // Compare scaling on this machine instead of imposing a fixed wall-clock budget.
        let smallDuration = medianDuration(small)
        let largeDuration = medianDuration(large)
        let ratio = largeDuration / smallDuration
        print("PERF insight_events_100x16=\(smallDuration)s insight_events_1000x16=\(largeDuration)s ratio=\(ratio)")
        XCTAssertLessThan(ratio, 25, "Ten times as many candidates must stay well below quadratic growth")
    }
    func testDisabledAndStaleAccountsRetainOnlyTheirMatchingPreviousObservations() throws {
        var accounts = (0..<7).map { index in
            AccountConfig(id: UUID(uuidString: String(format: "AAAAAAAA-AAAA-AAAA-AAAA-%012d", index))!,
                          provider: .snapshot, name: "Fixture \(index)", method: .snapshotFile, location: "/fixture.json")
        }
        let readings = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, reading(80, at: now)) })
        var state = QuotaInsightState()
        state.update(accounts: accounts, readings: readings, preferences: QuotaInsightPreferences(), now: now)
        let original = state.previous
        let windowKey = QuotaWindowSemantics(readings[accounts[0].id]!.windows[0])!.selectionKey
        let originalIdentities = state.identities
        accounts[0].enabled = false
        accounts[1].enabled = false
        var stale = readings
        // The source epoch changes for one stale account; its old quota observation must go away.
        stale[accounts[4].id]?.resetHistoryIdentity = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        stale.removeValue(forKey: accounts[5].id)
        let prefix = accounts[0].id.uuidString
        let retainedUnusualKeys = [prefix + "/", prefix + "/nested/window"]
        let observation = try XCTUnwrap(original[prefix + "/" + windowKey])
        for key in retainedUnusualKeys { state.previous[key] = observation }
        let rejectedKeys = [prefix.lowercased() + "/weekly", prefix, prefix + "x/weekly",
                            "/" + prefix + "/weekly", UUID().uuidString + "/weekly", "malformed"]
        for key in rejectedKeys { state.previous[key] = observation }
        // A matching prefix alone cannot retain a stale observation belonging to another identity.
        let mismatchedKey = accounts[2].id.uuidString + "/other-identity"
        state.previous[mismatchedKey] = observation
        let removed = accounts.removeLast() // A removed account must not retain its observations.
        state.update(accounts: accounts, readings: stale, preferences: QuotaInsightPreferences(), now: now.addingTimeInterval(300))
        for account in accounts.prefix(4) {
            let key = account.id.uuidString + "/" + windowKey
            XCTAssertEqual(state.previous[key], original[key])
            XCTAssertEqual(state.identities[account.id], originalIdentities[account.id])
        }
        for key in retainedUnusualKeys { XCTAssertEqual(state.previous[key], observation) }
        for key in rejectedKeys { XCTAssertNil(state.previous[key]) }
        XCTAssertNil(state.previous[mismatchedKey])
        XCTAssertFalse(state.previous.keys.contains { $0.hasPrefix(removed.id.uuidString + "/") })
        XCTAssertNil(state.previous[accounts[4].id.uuidString + "/" + windowKey])
        XCTAssertNil(state.previous[accounts[5].id.uuidString + "/auth"])
        XCTAssertNil(state.previous[accounts[5].id.uuidString + "/" + windowKey])
        XCTAssertTrue(state.events.isEmpty)
        try state.validate()
    }

    func testStaleObservationRetentionKeepsPreviousTraversalOrderAtCapacity() throws {
        var disabled = account
        disabled.enabled = false
        let active = AccountConfig(provider: .snapshot, name: "Active", method: .snapshotFile, location: "/active.json")
        let value = reading(80, at: now)
        var state = QuotaInsightState()
        state.update(accounts: [active], readings: [active.id: value], preferences: QuotaInsightPreferences(), now: now)
        let observation = try XCTUnwrap(state.previous[active.id.uuidString + "/auth"])
        state.previous = Dictionary(uniqueKeysWithValues: (0..<2046).map { (disabled.id.uuidString + "/window-\($0)", observation) })
        let activePrefix = active.id.uuidString + "/"
        state.previous[activePrefix + "first"] = observation
        state.previous[activePrefix + "second"] = observation
        let retainedKey = try XCTUnwrap(state.previous.first { $0.key.hasPrefix(activePrefix) }?.key)
        state.update(accounts: [disabled, active], readings: [active.id: value], preferences: QuotaInsightPreferences(), now: now.addingTimeInterval(300))
        XCTAssertEqual(state.previous.count, 2048)
        XCTAssertEqual(state.previous[activePrefix + "auth"], observation)
        XCTAssertEqual(state.previous[retainedKey], observation)
        XCTAssertEqual(state.previous.keys.filter { $0.hasPrefix(activePrefix) }.count, 2)
        try state.validate()
    }

    func testPreviousObservationUpdateScalingPerformance() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKENBAR_PERF"] == "1", "Opt-in performance regression")
        let preferences = QuotaInsightPreferences()
        func medianDuration(count: Int, disabled: Bool) -> Double {
            var accounts = (0..<count).map { index in
                AccountConfig(provider: .snapshot, name: "Fixture \(index)", method: .snapshotFile, location: "/fixture.json")
            }
            let readings = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, reading(80, at: now)) })
            var seed = QuotaInsightState()
            seed.update(accounts: accounts, readings: readings, preferences: preferences, now: now)
            if disabled { for index in accounts.indices { accounts[index].enabled = false } }
            var durations: [Double] = []
            for _ in 0..<3 {
                var state = seed
                let start = ProcessInfo.processInfo.systemUptime
                state.update(accounts: accounts, readings: readings, preferences: preferences, now: now.addingTimeInterval(300))
                durations.append(ProcessInfo.processInfo.systemUptime - start)
                XCTAssertEqual(state.previous.count, 2 * count)
                XCTAssertTrue(state.events.isEmpty)
            }
            return durations.sorted()[1]
        }
        for disabled in [true, false] {
            let small = medianDuration(count: 100, disabled: disabled)
            let large = medianDuration(count: 1000, disabled: disabled)
            let ratio = large / small
            print("PERF previous_observations_disabled=\(disabled) accounts_100=\(small)s accounts_1000=\(large)s ratio=\(ratio)")
            XCTAssertLessThan(ratio, 25, "Ten times as many accounts and observations must stay well below quadratic growth")
        }
    }

    func testResetRequiresAnElapsedPreviousDeadlineAndNewSourceObservation() {
        var state = QuotaInsightState(); let preferences = QuotaInsightPreferences()
        state.update(accounts: [account], readings: [account.id: reading(50, at: now, reset: now.addingTimeInterval(60))], preferences: preferences, now: now)
        let next = now.addingTimeInterval(120)
        state.update(accounts: [account], readings: [account.id: reading(100, at: next, reset: next.addingTimeInterval(3600))], preferences: preferences, now: next)
        XCTAssertEqual(state.events.filter { $0.kind == .reset }.count, 1)
        state.update(accounts: [account], readings: [account.id: reading(100, at: next, reset: next.addingTimeInterval(3600))], preferences: preferences, now: next.addingTimeInterval(10))
        XCTAssertEqual(state.events.filter { $0.kind == .reset }.count, 1)
    }
    func testStaleUnknownAndReserveCannotTriggerLowUsageOrInventZero() {
        var state = QuotaInsightState(), stale = reading(5, at: now.addingTimeInterval(-300))
        state.update(accounts: [account], readings: [account.id: stale], preferences: QuotaInsightPreferences(), now: now)
        XCTAssertTrue(state.events.isEmpty)
        stale = reading(0, at: now); stale.windows[0].group = "reserve"
        state.update(accounts: [account], readings: [account.id: stale], preferences: QuotaInsightPreferences(), now: now)
        XCTAssertTrue(state.events.isEmpty)
        stale.windows = []; stale.status = .unavailable
        state.update(accounts: [account], readings: [account.id: stale], preferences: QuotaInsightPreferences(), now: now)
        XCTAssertTrue(state.events.isEmpty)
    }
    func testAuthenticationIsLatchedAcrossTransportErrorsAndHistoryDropsOnIdentityChange() {
        var state = QuotaInsightState(), r = reading(5, at: now)
        state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
        r.status = .needsAuth
        state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now.addingTimeInterval(1))
        r.status = .unavailable
        state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now.addingTimeInterval(2))
        r.status = .needsAuth
        state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now.addingTimeInterval(3))
        XCTAssertEqual(state.events.filter { $0.kind == .authentication }.count, 1)
        r = reading(90, at: now.addingTimeInterval(4)); r.resetHistoryIdentity = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now.addingTimeInterval(4))
        XCTAssertTrue(state.events.isEmpty)
    }
    func testCardExpiryOnlyUsesKnownAvailableFutureCards() {
        var state = QuotaInsightState(), r = reading(90, at: now)
        r.resetCards = [ResetCard(status: "available", expiresAt: now.addingTimeInterval(3600)),
                       ResetCard(status: "available", expiresAt: nil), ResetCard(status: "available", expiresAt: now),
                       ResetCard(status: "redeemed", expiresAt: now.addingTimeInterval(3600))]
        state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
        XCTAssertEqual(state.events.filter { $0.kind == .expiry }.count, 1)
        state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now.addingTimeInterval(15))
        XCTAssertEqual(state.events.filter { $0.kind == .expiry }.count, 1)
    }
    func testResolvedQueuedEventsCannotShowAndVerifiedEmailChangeRebindsLegacySlot() throws {
        var state = QuotaInsightState(), r = reading(5, at: now)
        r.resetHistoryIdentity = nil; r.identityKey = String(repeating: "a", count: 64); r.email = "first@example.test"
        let preferences = QuotaInsightPreferences()
        state.update(accounts: [account], readings: [account.id: r], preferences: preferences, now: now)
        let event = try XCTUnwrap(state.events.first)
        XCTAssertTrue(state.isActionable(event, account: account, reading: r, preferences: preferences, now: now))
        var recovered = r; recovered.windows[0].remainingPercent = 80
        XCTAssertFalse(state.isActionable(event, account: account, reading: recovered, preferences: preferences, now: now))
        var changed = r; changed.email = "second@example.test"
        XCTAssertFalse(state.isActionable(event, account: account, reading: changed, preferences: preferences, now: now))
        state.update(accounts: [account], readings: [account.id: changed], preferences: preferences, now: now.addingTimeInterval(1))
        XCTAssertEqual(state.events.count, 1); XCTAssertNotEqual(state.events[0].identity, event.identity)
        let newEvent = state.events[0]
        changed.email = nil
        state.update(accounts: [account], readings: [account.id: changed], preferences: preferences, now: now.addingTimeInterval(2))
        XCTAssertEqual(state.events[0].identity, newEvent.identity)
        try state.validate()
    }

    func testReportedCardRemindersRequireFreshOfficialEvidenceAndNeverOverrideNativeZero() {
        var r = reading(90, at: now)
        let card = ResetCard(status: "available", expiresAt: now.addingTimeInterval(600))
        r.reportedResetCards = ReportedResetCards(available: 1, detailsAt: now, provenance: .officialWeb, cards: [card])
        XCTAssertEqual(QuotaInsightState.remindableCards(r, now: now).count, 1)
        r.reportedResetCards?.detailsAt = now.addingTimeInterval(-301)
        XCTAssertTrue(QuotaInsightState.remindableCards(r, now: now).isEmpty)
        r.reportedResetCards?.detailsAt = now; r.reportedResetCards?.provenance = .ownerConfirmed
        XCTAssertTrue(QuotaInsightState.remindableCards(r, now: now).isEmpty)
        r.reportedResetCards?.provenance = .officialWeb; r.resetCardsAvailable = 0; r.resetCards = [card]
        XCTAssertTrue(QuotaInsightState.remindableCards(r, now: now).isEmpty)
    }

    @MainActor
    func testDemoAndEmptyInboxLeaveRealUnreadRemindersUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QuotaInsights.Inbox." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let observed = Date().addingTimeInterval(-5)
        var removed = account
        removed.id = UUID()
        var state = QuotaInsightState()
        let low = reading(5, at: observed)
        state.update(accounts: [account, removed], readings: [account.id: low, removed.id: low],
                     preferences: QuotaInsightPreferences(), now: observed)
        XCTAssertEqual(state.events.count, 2)
        let file = root.appendingPathComponent("quota-insights.json")
        let saved = try JSONEncoder().encode(state)
        try saved.write(to: file)
        try JSONEncoder().encode([account]).write(to: root.appendingPathComponent("accounts.json"))

        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        XCTAssertEqual(store.storeInsights.visibleInsightEvents.map(\.accountID), [account.id])
        XCTAssertEqual(store.storeInsights.unreadInsightCount, 1)
        store.loadDemo()
        XCTAssertTrue(store.storeInsights.visibleInsightEvents.isEmpty)
        XCTAssertEqual(store.storeInsights.unreadInsightCount, 0)
        store.storeInsights.markInsightsRead()
        store.exitDemo()
        XCTAssertEqual(store.storeInsights.unreadInsightCount, 1)

        store.accounts = []
        store.storeInsights.markInsightsRead()
        XCTAssertNil(store.insightState.readAt)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        store.accounts = [account]
        store.storeInsights.markInsightsRead()
        XCTAssertEqual(store.storeInsights.unreadInsightCount, 0)
        let restored = AppStore(directory: root, startTimers: false, defaults: defaults)
        XCTAssertEqual(restored.storeInsights.unreadInsightCount, 0)
        XCTAssertEqual(restored.storeInsights.visibleInsightEvents.map(\.accountID), [account.id])
    }

    @MainActor
    func testCommonPopupGateHonorsQuietTimeAndFavoritesStayIndependentOfEnabled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QuotaInsights." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        store.setCalendarTimeZone("UTC")
        store.accounts = [account]; store.readings = [account.id: reading(90, at: now)]
        store.storeInsights.toggleFavorite(account)
        var preferences = store.insightPreferences; preferences.filter = .favorites
        store.storeInsights.updateInsightPreferences(preferences)
        XCTAssertEqual(store.visibleDashboardAccounts.count, 1)
        XCTAssertTrue(store.accounts[0].enabled)
        let formatter = ISO8601DateFormatter()
        XCTAssertFalse(store.noticeCenter.allowsDelivery(at: formatter.date(from: "2026-10-28T23:00:00Z")!, timeZone: TimeZone(identifier: "UTC")!))
        XCTAssertTrue(store.noticeCenter.allowsDelivery(at: formatter.date(from: "2026-10-28T12:00:00Z")!, timeZone: TimeZone(identifier: "UTC")!))
        XCTAssertFalse(try store.storeCloudSync.exportCloudRecords().keys.contains { $0.contains("insight") || $0.contains("favorite") })
    }

    func testQuietHoursCrossMidnightAndDoNotSuppressRecording() {
        var prefs = QuotaInsightPreferences(); let utc = TimeZone(secondsFromGMT: 0)!
        let formatter = ISO8601DateFormatter()
        XCTAssertTrue(prefs.isQuiet(at: formatter.date(from: "2026-10-28T23:00:00Z")!, timeZone: utc))
        XCTAssertTrue(prefs.isQuiet(at: formatter.date(from: "2026-10-28T07:00:00Z")!, timeZone: utc))
        XCTAssertFalse(prefs.isQuiet(at: formatter.date(from: "2026-10-28T08:00:00Z")!, timeZone: utc))
        prefs.quietEnd = prefs.quietStart
        XCTAssertFalse(prefs.isQuiet(at: now, timeZone: utc))
        var state = QuotaInsightState()
        state.update(accounts: [account], readings: [account.id: reading(5, at: now)], preferences: prefs, now: now)
        XCTAssertEqual(state.events.count, 1)
    }

    @MainActor
    func testDashboardGroupsRetainCatalogOrderAndFilterCountsFollowTheCodingScope() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QuotaInsights.Dashboard." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        store.now = now

        func snapshot(_ slot: String, _ label: String) -> AccountConfig {
            AccountConfig(provider: .snapshot, name: label, method: .snapshotFile, location: "/fixture.json",
                          sourceAccountID: slot, serviceLabel: label)
        }
        let codex = snapshot("codex-1", "Codex")
        var web = snapshot("gemini-web", "Gemini Web")
        var cli = snapshot("gemini-cli", "Gemini CLI")
        web.displayOrder = .init(providerKey: "google", providerWeight: 50, accountWeight: 20)
        cli.displayOrder = .init(providerKey: "google", providerWeight: 50, accountWeight: 10)
        store.accounts = [web, codex, cli]
        store.readings = [web.id: reading(40, at: now), cli.id: reading(15, at: now)]
        var prefs = QuotaInsightPreferences(favorites: [web.id, UUID()])
        store.storeInsights.updateInsightPreferences(prefs)

        let all = store.dashboardAccountList
        XCTAssertEqual(all.groups.map(\.id), ["google", "openai"])
        XCTAssertEqual(all.groups.map(\.title), ["Google", "OpenAI"])
        XCTAssertEqual(all.groups.map { $0.accounts.map(\.id) }, [[cli.id, web.id], [codex.id]])
        XCTAssertEqual(all.count(for: .all), 3)
        XCTAssertEqual(all.count(for: .attention), 2) // Low quota and no first reading.
        XCTAssertEqual(all.count(for: .favorites), 1) // The saved UUID of a removed account is excluded.

        prefs.filter = .attention
        store.storeInsights.updateInsightPreferences(prefs)
        XCTAssertEqual(store.visibleDashboardAccounts.map(\.id), [cli.id, codex.id])

        prefs.codingOnly = true
        prefs.filter = .favorites
        store.storeInsights.updateInsightPreferences(prefs)
        let codingFavorites = store.dashboardAccountList
        XCTAssertTrue(codingFavorites.groups.isEmpty)
        XCTAssertEqual(codingFavorites.count(for: .all), 2)
        XCTAssertEqual(codingFavorites.count(for: .attention), 2)
        XCTAssertEqual(codingFavorites.count(for: .favorites), 0)

        prefs.codingOnly = false
        store.storeInsights.updateInsightPreferences(prefs)
        XCTAssertEqual(store.visibleDashboardAccounts.map(\.id), [web.id])
    }

    @MainActor
    func testCodingOnlyFilteringPersistsLocallyWithoutSyncingAndDecodesLegacyPreferences() throws {
        let legacyData = Data(#"{"favorites":[],"filter":"all","thresholds":[20,10],"expiryHours":24,"quietStart":22,"quietEnd":8,"passiveNotices":false}"#.utf8)
        let decoded = try JSONDecoder().decode(QuotaInsightPreferences.self, from: legacyData)
        XCTAssertFalse(decoded.codingOnly)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "QuotaInsights.CodingOnly." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }

        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        let codex = AccountConfig(provider: .snapshot, name: "Codex 1", method: .snapshotFile, location: "/codex.json", sourceAccountID: "codex-1", serviceLabel: "Codex 1")
        let agy = AccountConfig(provider: .snapshot, name: "Antigravity 2", method: .snapshotFile, location: "/agy.json", sourceAccountID: "antigravity-2", serviceLabel: "Antigravity 2")
        let geminiWeb = AccountConfig(provider: .snapshot, name: "Gemini Web 1", method: .snapshotFile, location: "/web.json", sourceAccountID: "gemini-web", serviceLabel: "Gemini Web 1")
        let today = AccountConfig(provider: .snapshot, name: "TodayAI 中国版", method: .snapshotFile, location: "/today.json", sourceAccountID: "today-cn", serviceLabel: "TodayAI 中国版")
        let api = AccountConfig(provider: .snapshot, name: "Gemini API", method: .snapshotFile, location: "/api.json", sourceAccountID: "gemini-api", serviceLabel: "Gemini API")

        store.accounts = [codex, agy, geminiWeb, today, api]
        var codexReading = reading(80, at: now); codexReading.category = "coding"
        var agyReading = reading(80, at: now); agyReading.category = "coding"
        var webReading = reading(80, at: now); webReading.category = "chat"
        var todayReading = reading(80, at: now); todayReading.category = "chat"
        var apiReading = reading(80, at: now); apiReading.category = "api"
        store.readings = [codex.id: codexReading, agy.id: agyReading, geminiWeb.id: webReading, today.id: todayReading, api.id: apiReading]

        XCTAssertEqual(store.visibleDashboardAccounts.count, 5)
        var prefs = store.insightPreferences; prefs.codingOnly = true
        store.storeInsights.updateInsightPreferences(prefs)
        XCTAssertEqual(Set(store.visibleDashboardAccounts.map(\.id)), [codex.id, agy.id])

        store.setCalendarCodingOnly(true)
        let restored = AppStore(directory: root, startTimers: false, defaults: defaults)
        XCTAssertTrue(restored.insightPreferences.codingOnly)
        XCTAssertTrue(restored.calendarCodingOnly)
        XCTAssertFalse(try store.storeCloudSync.exportCloudRecords().keys.contains { $0.lowercased().contains("coding") })
    }
}
