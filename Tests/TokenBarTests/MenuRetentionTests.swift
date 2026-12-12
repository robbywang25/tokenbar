import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class MenuRetentionTests: XCTestCase {
    @MainActor
    func testMenuDistinguishesTinyBalanceZeroUnlimitedAndMissingAfterFailure() throws {
        let f = try MenuFixture()
        defer { f.remove() }
        let store = f.store()
        store.accounts = [f.account]
        let now = store.now
        func read(_ percent: Double?, unlimited: Bool) {
            let window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent, unlimited: unlimited)
            store.setReading(AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [window]), for: f.account)
        }
        read(nil, unlimited: true)
        let presenter = store.menuBarPresenter
        let metric = try XCTUnwrap(presenter.availableMenuMetrics.first)
        presenter.setMenuMetric(metric, enabled: true)
        for (percent, unlimited, expected) in [(Double?.none, true, "∞"), (0, true, "∞"), (0.01, false, "<1%"),
                                                (0.49, false, "<1%"), (0, false, "0%")] {
            read(percent, unlimited: unlimited)
            XCTAssertEqual(presenter.statusItemSnapshot().accessibilityTitle, expected)
            presenter.rememberMenuReadings()
            store.setReading(AccountReading(status: .unavailable, checkedAt: now), for: f.account)
            XCTAssertEqual(presenter.statusItemSnapshot().accessibilityTitle, "~" + expected)
        }
        store.setReading(AccountReading(status: .unavailable, checkedAt: now, reason: "invalid_data"), for: f.account)
        XCTAssertEqual(presenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    @MainActor
    func testHistoryUsesRealObservationEvenWhenALaterFetchReplaysAnOlderSnapshot() throws {
        let f = try MenuFixture(); defer { f.remove() }
        let store = f.store()
        let now = store.now
        store.accounts = [f.account]
        func sample(_ percent: Double, _ success: TimeInterval, _ source: TimeInterval?) -> AccountReading {
            AccountReading(status: .stale, checkedAt: now, lastSuccessAt: now.addingTimeInterval(success),
                windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent)],
                sourceCollectedAt: source.map(now.addingTimeInterval), sourceCollectedAtPresent: true)
        }
        let first = sample(0, -360, -400)
        store.setReading(first, for: f.account)
        store.menuBarPresenter.rememberMenuReadings()
        store.menuBarPresenter.rememberMenuChoices(persist: false)
        for replay in [sample(90, -10, -900), sample(90, -10, nil), sample(90, -10, 120)] {
            store.setReading(replay, for: f.account)
            XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~0%")
            store.menuBarPresenter.rememberMenuReadings()
            XCTAssertEqual(store.readingCache[f.id]?.menu?.reading.observationTime, first.observationTime)
        }
        store.setReading(sample(73, -350, -370), for: f.account)
        store.menuBarPresenter.rememberMenuReadings()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~73%")
    }

    @MainActor
    func testRecentHistoricalCacheStillUsesStaleValueAndRealTimeInTooltip() throws {
        let f = try MenuFixture(); defer { f.remove() }
        let store = f.store()
        let now = Date()
        store.now = now
        store.accounts = [f.account]
        let observed = now.addingTimeInterval(-30)
        let cached = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 67)], credits: 125,
            sourceCollectedAt: observed)
        store.readings[f.id] = cached
        store.menuBarPresenter.rememberMenuReadings()
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == f.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        let credits = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first { $0.kind == .credits })
        store.menuBarPresenter.setMenuMetric(credits, enabled: true)
        store.readings[f.id] = AccountReading(status: .unavailable, checkedAt: now)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~67% · ~125")
        let time = try XCTUnwrap(FreshnessLevel.stale.observationText(observedAt: observed, at: now))
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains(time))
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("~125 点"))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().title.segments, [.staleValue("~67%"), .text(" · "), .staleValue("~125")])
    }

    @MainActor
    func testServiceGroupingKeepsClaudeCardsAndSwitchesAdjacentWithoutChangingSelectionIDs() throws {
        let f = try MenuFixture(); defer { f.remove() }
        let store = f.store()
        let services = ["Codex", "Claude Code", "Cursor", "Grok Build", "Claude", "Codex"]
        store.accounts = services.enumerated().map { i, label in
            AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: "/fixture/\(i)", serviceLabel: label)
        }
        let original = store.accounts.map(\.id), now = Date()
        for account in store.accounts {
            store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 63)])
            if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == account.id && $0.windowID == "week" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        }
        XCTAssertEqual(store.orderedAccounts.map(\.id), [original[0], original[5], original[1], original[4], original[3], original[2]])
        XCTAssertEqual(store.menuBarPresenter.availableMenuMetrics.map(\.accountID), store.orderedAccounts.map(\.id))
        XCTAssertEqual(store.accounts.map(\.id), original)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection.count, 6)
    }

    @MainActor
    func testFailedRefreshRetainsNumbersAcrossRestartButNeverMakesAlertsOrReadingFresh() async throws {
        let f = try MenuFixture(); defer { f.remove() }
        try f.write(percent: 67)
        let store = f.store(); try await store.accountRegistry.connect(f.account)
        let observed = try XCTUnwrap(store.readings[f.account.id]?.lastSuccessAt)
        try Data("unavailable fixture".utf8).write(to: f.file)
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~67%")
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("上次 "))
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("暂时不可用"))
        XCTAssertNil(store.readings[f.account.id]?.lastSuccessAt)
        XCTAssertFalse(store.readings[f.account.id]!.isFresh(at: Date()))
        XCTAssertNil(store.storeInsights.nextNotice(at: nil, only: .useBeforeReset)?.expiry)
        let restored = f.store()
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~67%")
        let data = try f.persistedCache()
        XCTAssertEqual(data[f.account.id.uuidString]?.menu?.reading.lastSuccessAt, observed)
        try f.write(percent: 54)
        await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "54%")
        XCTAssertFalse(restored.menuBarPresenter.statusItemSnapshot().toolTip.contains("上次 "))
    }

    @MainActor
    func testCachedValuesCannotCrossEmailIdentityEpochOrSourceChanges() async throws {
        for change in ["email", "identity", "epoch", "source"] {
            let f = try MenuFixture(); defer { f.remove() }
            try f.write(percent: 67)
            let store = f.store(); try await store.accountRegistry.connect(f.account)
            if change == "source" {
                var account = f.account; account.location += ".different"
                try JSONEncoder().encode([account]).write(to: f.state.appendingPathComponent("accounts.json"))
                XCTAssertEqual(withExtendedLifetime(f.store()) { $0.menuBarPresenter.statusItemSnapshot().accessibilityTitle }, "—")
                XCTAssertEqual(withExtendedLifetime(f.store()) { $0.menuBarPresenter.statusItemSnapshot().accessibilityTitle }, "—", "Invalidation must survive a second restart.")
                continue
            }
            try f.write(percent: nil, status: "needs_auth", email: change == "email" ? "new@example.test" : "old@example.test",
                identity: change == "identity" ? "different" : "one",
                epoch: change == "epoch" ? "12345678-1234-1234-1234-123456789abc" : "12345678-1234-1234-1234-123456789aaa")
            await store.refreshScheduler.refresh()
            XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—", change)
            XCTAssertEqual(withExtendedLifetime(f.store()) { $0.menuBarPresenter.statusItemSnapshot().accessibilityTitle }, "—", change)
        }
    }

    @MainActor
    func testSameIdentityAuthenticationFailureKeepsLastValueAndRemovalDeletesIt() async throws {
        let f = try MenuFixture(); defer { f.remove() }
        try f.write(percent: 67); let store = f.store(); try await store.accountRegistry.connect(f.account)
        try f.write(percent: nil, status: "needs_auth"); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~67%")
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("需要登录"))
        store.accountRegistry.remove(f.account)
        XCTAssertEqual(withExtendedLifetime(f.store()) { $0.menuBarPresenter.statusItemSnapshot().accessibilityTitle }, "—")
        let cache = try f.persistedCache()
        XCTAssertTrue(cache.isEmpty)
    }

    @MainActor
    func testExplicitInvalidDataClearsFallbackAndDemoDoesNotReplaceLiveCache() async throws {
        let f = try MenuFixture(); defer { f.remove() }
        try f.write(percent: 67); let store = f.store(); try await store.accountRegistry.connect(f.account)
        let file = f.state.appendingPathComponent("reading-cache.json"), before = try Data(contentsOf: file)
        store.loadDemo(); await store.refreshScheduler.refresh()
        XCTAssertEqual(try Data(contentsOf: file), before)
        store.exitDemo()
        try f.write(percent: nil, status: "unavailable", reason: "invalid_data"); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertEqual(withExtendedLifetime(f.store()) { $0.menuBarPresenter.statusItemSnapshot().accessibilityTitle }, "—")
    }

    @MainActor
    func testBadOrFutureCacheTimestampNeverDisplaysOrCrashes() throws {
        for time in [Date?.none, Date?.some(Date().addingTimeInterval(3600))] {
            let f = try MenuFixture(); defer { f.remove() }
            try JSONEncoder().encode([f.account]).write(to: f.state.appendingPathComponent("accounts.json"))
            let reading = AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: time,
                windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 99)])
            let cache = MenuReadingCache(account: f.account, reading: reading)
            try JSONEncoder().encode([f.account.id: cache]).write(to: f.state.appendingPathComponent("menu-readings.json"))
            let store = f.store()
            XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        }
    }

    @MainActor
    func testLegacyCachesMigrateTogetherAndRemainUntouchedAfterRefreshAndRemoval() async throws {
        let f = try MenuFixture(); defer { f.remove() }
        let originals = try f.seedLegacyCaches()
        let store = f.store()
        XCTAssertEqual(store.readings[f.account.id]?.status, .needsAuth)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~67%")
        XCTAssertEqual(store.accountRegistry.accountEmail(f.account), "legacy@example.test")
        let record = try XCTUnwrap(f.persistedCache()[f.account.id.uuidString])
        XCTAssertEqual(record.sourceSignature, AccountEmail.sourceSignature(f.account))
        XCTAssertEqual(record.reading?.status, .needsAuth)
        XCTAssertEqual(record.menu?.reading.visibleWindows.first?.remainingPercent, 67)
        XCTAssertEqual(record.email?.email, "legacy@example.test")
        XCTAssertEqual(withExtendedLifetime(f.store()) { $0.menuBarPresenter.statusItemSnapshot().accessibilityTitle }, "~67%")
        try f.write(percent: 54, email: "legacy@example.test")
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "54%")
        store.accountRegistry.remove(f.account)
        XCTAssertTrue(try f.persistedCache().isEmpty)
        XCTAssertEqual(withExtendedLifetime(f.store()) { $0.menuBarPresenter.statusItemSnapshot().accessibilityTitle }, "—")
        for (name, data) in originals {
            XCTAssertEqual(try Data(contentsOf: f.state.appendingPathComponent(name)), data, name)
        }
    }

    @MainActor
    func testUnreadableUnifiedCacheNeverFallsBackToLegacyOrOverwritesOriginal() async throws {
        let f = try MenuFixture(); defer { f.remove() }
        let originals = try f.seedLegacyCaches()
        let cache = f.state.appendingPathComponent("reading-cache.json")
        let broken = Data("unreadable unified cache fixture".utf8)
        try broken.write(to: cache)
        let store = f.store()
        XCTAssertNil(store.readings[f.account.id])
        XCTAssertNil(store.accountRegistry.accountEmail(f.account))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertNotNil(store.errorMessage)
        await store.refreshScheduler.refresh()
        XCTAssertEqual(try Data(contentsOf: cache), broken)
        let restarted = f.store()
        XCTAssertNil(restarted.accountRegistry.accountEmail(f.account))
        XCTAssertEqual(restarted.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertEqual(try Data(contentsOf: cache), broken)
        for (name, data) in originals {
            XCTAssertEqual(try Data(contentsOf: f.state.appendingPathComponent(name)), data, name)
        }
    }

    @MainActor
    func testTenSecondDefaultAndSavedIntervalChoices() throws {
        let f = try MenuFixture(); defer { f.remove() }
        let store = f.store(); XCTAssertEqual(store.refreshSeconds, 10)
        store.updateRefreshInterval(15); XCTAssertEqual(f.store().refreshSeconds, 15)
        store.updateRefreshInterval(30); XCTAssertEqual(f.store().refreshSeconds, 30)
        store.updateRefreshInterval(10); XCTAssertEqual(f.store().refreshSeconds, 10)
        store.updateRefreshInterval(1); XCTAssertEqual(store.refreshSeconds, 10)
    }
}

private final class MenuFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let id = UUID(), suite = "MenuRetention." + UUID().uuidString
    var state: URL { root.appendingPathComponent("state") }
    var file: URL { root.appendingPathComponent("source.json") }
    var account: AccountConfig { AccountConfig(id: id, provider: .snapshot, name: "Fixture", method: .snapshotFile, location: file.path) }
    init() throws {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        UserDefaults(suiteName: suite)!.set(false, forKey: "showsAgentPrefix.v1")
    }
    @MainActor func store() -> AppStore { AppStore(directory: state, startTimers: false, defaults: UserDefaults(suiteName: suite)!) }
    func persistedCache() throws -> [String: ReadingCache] {
        let file = PersistenceFile<[String: ReadingCache]>(name: "reading-cache.json", schemaVersion: 1)
        guard case let .loaded(cache) = PersistenceStore(directory: state).load(file) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return cache
    }
    func seedLegacyCaches() throws -> [String: Data] {
        let now = Date()
        let good = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 67)],
            email: "legacy@example.test", identityKey: "fixture-identity")
        let current = AccountReading(status: .needsAuth, checkedAt: now, lastSuccessAt: nil,
            detail: "需要登录", identityKey: "fixture-identity")
        let email = RememberedAccountEmail(email: "legacy@example.test",
            sourceSignature: AccountEmail.sourceSignature(account), identityKey: "fixture-identity")
        let originals = [
            "readings.json": try JSONEncoder().encode([account.id: current]),
            "menu-readings.json": try JSONEncoder().encode([account.id: MenuReadingCache(account: account, reading: good)]),
            "account-emails.json": try JSONEncoder().encode([account.id: email])
        ]
        try JSONEncoder().encode([account]).write(to: state.appendingPathComponent("accounts.json"))
        let metric = MenuQuotaMetric(accountID: account.id, windowID: "weekly", accountName: "legacy@example.test",
                                    windowLabel: "每周", group: "default")
        UserDefaults(suiteName: suite)!.set(try JSONEncoder().encode([metric]), forKey: "menuQuotaMetrics.v1")
        for (name, data) in originals { try data.write(to: state.appendingPathComponent(name)) }
        return originals
    }
    func write(percent: Double?, status: String = "connected", email: String = "old@example.test", identity: String = "one", epoch: String = "12345678-1234-1234-1234-123456789aaa", reason: String? = nil) throws {
        let now = Date()
        var row: [String: Any] = ["status": status, "profile": ["email": email], "identity": ["provider": "fixture", "accountID": identity], "resetHistoryIdentity": epoch,
            "checkedAt": now.timeIntervalSince1970, "windows": []]
        if let percent {
            row["lastSuccessAt"] = now.timeIntervalSince1970
            row["windows"] = [["id": "weekly", "label": "每周", "remainingPercent": percent,
                               "startsAt": now.addingTimeInterval(-600000).timeIntervalSince1970, "resetsAt": now.addingTimeInterval(3600).timeIntervalSince1970]]
        }
        if let reason { row["reason"] = reason }
        try JSONSerialization.data(withJSONObject: row).write(to: file)
    }
    func remove() { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
}
