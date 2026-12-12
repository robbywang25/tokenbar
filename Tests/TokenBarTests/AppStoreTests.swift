import Foundation
import XCTest
@testable import TokenBar

final class AppStoreTests: XCTestCase {
    @MainActor
    func testPartialLegacyMigrationPreservesFilesAndDoesNotCommitIncompleteCache() async throws {
        let fixture = try StoreFixture(); defer { fixture.remove() }
        let config = try fixture.snapshot(name: "Fixture", accountID: "legacy")
        try FileManager.default.createDirectory(at: fixture.state, withIntermediateDirectories: true)
        try JSONEncoder().encode([config]).write(to: fixture.state.appendingPathComponent("accounts.json"))
        let reading = AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: Date(),
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 37)])
        let original = try JSONEncoder().encode([config.id: reading])
        let legacy = fixture.state.appendingPathComponent("readings.json")
        try original.write(to: legacy)
        let corrupt = fixture.state.appendingPathComponent("menu-readings.json")
        try Data("corrupt synthetic cache".utf8).write(to: corrupt)
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(store.readings[config.id], reading)
        XCTAssertTrue(store.issues.contains { $0.key == .legacyMenuReadingsUnreadable })
        await store.refreshScheduler.refresh()
        XCTAssertEqual(try Data(contentsOf: legacy), original)
        XCTAssertEqual(try String(contentsOf: corrupt, encoding: .utf8), "corrupt synthetic cache")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("reading-cache.json").path))
    }

    @MainActor
    func testRuntimeSourceChangeClearsAllReadingMetadata() async throws {
        let fixture = try StoreFixture(); defer { fixture.remove() }
        let config = try fixture.snapshot(name: "Fixture", accountID: "original")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(config)
        XCTAssertNotNil(store.readings[config.id])
        store.accounts[0].location += ".replacement"
        let replacement = store.accounts[0]
        XCTAssertNil(store.readings[config.id])
        XCTAssertNil(store.accountRegistry.accountEmail(replacement))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    @MainActor
    func testUnreadableAccountsRejectMutationsUntilRelaunchAndPreserveOriginal() async throws {
        let fixture = try StoreFixture(); defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.state, withIntermediateDirectories: true)
        let file = fixture.state.appendingPathComponent("accounts.json")
        let original = Data("corrupt synthetic account configuration".utf8)
        try original.write(to: file)
        let config = try fixture.snapshot(name: "Fixture", accountID: "synthetic")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(store.issues.first(where: { $0.key == .accountsUnreadable })?.text, AppIssue.accountsUnreadableMessage)
        XCTAssertNotNil(store.accountRegistry.remove(config))
        do { try await store.accountRegistry.connect(config); XCTFail("Corrupt accounts must reject connection") }
        catch { XCTAssertTrue(error is AccountMutationError) }
        XCTAssertThrowsError(try store.storePersistence.save([config], name: "accounts.json"))
        XCTAssertThrowsError(try store.storeCloudSync.exportCloudRecords(), "Unreadable accounts must not be exported as cloud deletions")
        await store.refreshScheduler.refresh()
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("reading-cache.json").path))
        try JSONEncoder().encode([AccountConfig]()).write(to: file)
        store.loadDemo(); store.exitDemo()
        XCTAssertNotNil(store.accountRegistry.remove(config), "Quarantine lasts for this process even after external repair")
        let relaunched = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertFalse(relaunched.issues.contains { $0.key == .accountsUnreadable })
        try await relaunched.accountRegistry.connect(config)
        XCTAssertEqual(relaunched.accounts, [config])
    }

    @MainActor
    func testIssuesCoexistReplaceByKeyAndClearOnlyAfterTheirOperationSucceeds() throws {
        let fixture = try StoreFixture(); defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.state, withIntermediateDirectories: true)
        for file in ["snapshot-sources.json", "quota-insights.json", ResetCalendarHistory.fileName] {
            try Data("corrupt synthetic state".utf8).write(to: fixture.state.appendingPathComponent(file))
        }
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(Set(store.issues.map(\.key)), [.snapshotSourcesUnreadable, .insightsUnreadable, .resetHistoryUnreadable])
        store.setIssue(.accountsWriteFailed, "第一次失败")
        store.setIssue(.accountsWriteFailed, "再次失败")
        XCTAssertEqual(store.issues.filter { $0.key == .accountsWriteFailed }.map(\.text), ["再次失败"])
        try store.storePersistence.save([AccountConfig](), name: "accounts.json")
        XCTAssertFalse(store.issues.contains { $0.key == .accountsWriteFailed })
        XCTAssertEqual(store.issues.count, 3)
        XCTAssertEqual(store.errorMessage, store.issues.first?.text)
    }

    @MainActor
    func testUnchangedSnapshotDoesNotRewriteCacheOrAccountFiles() async throws {
        let fixture = try StoreFixture(); defer { fixture.remove() }
        let config = try fixture.snapshot(name: "Fixture", accountID: "stable")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(config)
        // The first refresh imports the source display order into the account config.
        await store.refreshScheduler.refresh()
        let files = ["accounts.json", "reading-cache.json"]
        let before = try files.map { try FileManager.default.attributesOfItem(atPath: fixture.state.appendingPathComponent($0).path)[.systemFileNumber] as? NSNumber }
        // The fixed snapshot has the same timestamps and values on every fetch.
        await store.refreshScheduler.refresh()
        let after = try files.map { try FileManager.default.attributesOfItem(atPath: fixture.state.appendingPathComponent($0).path)[.systemFileNumber] as? NSNumber }
        XCTAssertEqual(before, after)
    }

    @MainActor
    func testAgentPrefixesDefaultOnGroupOnlySameAccountAndPersistOffWithoutChangingSelections() async throws {
        let fixture = try StoreFixture(showsAgentPrefix: nil)
        defer { fixture.remove() }
        var first = try fixture.snapshot(name: "Legacy Personal Name", accountID: "one", windows: [["id": "weekly", "remainingPercent": 63]], credits: ["remaining": 25_800])
        first.serviceLabel = "codex"
        var second = try fixture.snapshot(name: "Another Personal Name", accountID: "two", windows: [["id": "weekly", "remainingPercent": 12]])
        second.serviceLabel = "CODEX"
        var third = try fixture.snapshot(name: "Third Personal Name", accountID: "three", windows: [["id": "weekly", "remainingPercent": 98]])
        third.serviceLabel = "Grok Build"
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertTrue(store.showsAgentPrefix)
        try await store.accountRegistry.connect(first)
        try await store.accountRegistry.connect(second)
        try await store.accountRegistry.connect(third)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "Codex 63%")
        let credits = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind == .credits }))
        store.menuBarPresenter.setMenuMetric(credits, enabled: true)
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == second.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == third.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        store.readings[first.id]?.email = "fixture@example.com"
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "Codex 63% · 25.8k · Codex 12% · Grok 98%")
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.contains("fixture@example.com"))
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.contains("Personal Name"))
        let selection = store.menuQuotaSelection
        let tooltip = store.menuBarPresenter.statusItemSnapshot().toolTip
        store.menuBarPresenter.setShowsAgentPrefix(false)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "63% · 25.8k · 12% · 98%")
        XCTAssertEqual(store.menuQuotaSelection, selection)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().toolTip, tooltip)
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertFalse(restored.showsAgentPrefix)
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "63% · 25.8k · 12% · 98%")
        XCTAssertEqual(restored.menuQuotaSelection, selection)
        restored.menuBarPresenter.setShowsAgentPrefix(true)
        XCTAssertTrue(AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults).showsAgentPrefix)
        restored.now = Date().addingTimeInterval(121)
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "Codex ~63% · ~25.8k · Codex ~12% · Grok ~98%")
        for metric in restored.menuBarPresenter.availableMenuMetrics { restored.menuBarPresenter.setMenuMetric(metric, enabled: false) }
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    @MainActor
    func testStartingInDemoSkipsProfileLoadAndRejectsConnectionsBeforeValidation() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let config = try fixture.snapshot(name: "Local", accountID: "first")
        try FileManager.default.createDirectory(at: fixture.state, withIntermediateDirectories: false)
        let file = fixture.state.appendingPathComponent("accounts.json")
        let bytes = try JSONEncoder().encode([config])
        try bytes.write(to: file)
        fixture.defaults.set(60.0, forKey: "refreshSeconds")
        let workspace = GodWorkspace(directory: fixture.state, defaults: fixture.defaults, startTimers: true, startInDemo: true)
        defer { workspace.stop() }
        let store = workspace.store
        XCTAssertTrue(store.isDemo)
        XCTAssertEqual(store.accounts.count, 3)
        XCTAssertNil(store.initialRestoreTask)
        XCTAssertNil(fixture.defaults.object(forKey: NoticeCenter.preferencesKey))
        XCTAssertNil(store.widgetSnapshot())
        XCTAssertEqual(store.refreshSeconds, 10)
        do { try await store.accountRegistry.connect(config); XCTFail("Must exit demo before connecting") }
        catch is CancellationError {}
        do { try await store.accountRegistry.connectSnapshotSource(config); XCTFail("Must exit demo before subscribing") }
        catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(store.persistence.writeCounts.isEmpty)
        store.exitDemo()
        XCTAssertEqual(store.accounts, [config])
        XCTAssertEqual(store.refreshSeconds, 60)
        XCTAssertNotNil(store.widgetSnapshot())
    }

    @MainActor
    func testDemoRestoresRefreshRangeAndFiltersEvenAfterAnotherPreferenceEdit() throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        defer { store.stop() }
        store.updateRefreshInterval(30)
        store.setTrendRange(.day)
        let saved = QuotaInsightPreferences(filter: .favorites, thresholds: [30], codingOnly: true)
        store.storeInsights.updateInsightPreferences(saved)
        store.loadDemo()
        XCTAssertEqual(store.visibleDashboardAccounts.count, 3)
        store.updateRefreshInterval(120)
        store.setTrendRange(.week)
        store.storeInsights.updateInsightPreferences(QuotaInsightPreferences(filter: .attention))
        XCTAssertEqual(fixture.defaults.double(forKey: "refreshSeconds"), 30)
        store.exitDemo()
        XCTAssertEqual(store.refreshSeconds, 30)
        XCTAssertEqual(store.trendRange, .day)
        XCTAssertEqual(store.insightPreferences, saved)
        store.storeInsights.updateInsightPreferences(store.insightPreferences)
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(restored.insightPreferences, saved)
        XCTAssertEqual(restored.refreshSeconds, 30)
    }

    @MainActor
    func testAgentPrefixDemoChangesNeverPersistAndExitRestoresPreference() throws {
        let fixture = try StoreFixture(showsAgentPrefix: nil)
        defer { fixture.remove() }
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        store.loadDemo()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "Codex 32%")
        store.menuBarPresenter.setShowsAgentPrefix(false)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "32%")
        XCTAssertNil(fixture.defaults.object(forKey: "showsAgentPrefix.v1"))
        store.exitDemo()
        XCTAssertTrue(store.showsAgentPrefix)
        store.menuBarPresenter.setShowsAgentPrefix(false)
        store.loadDemo()
        store.menuBarPresenter.setShowsAgentPrefix(true)
        XCTAssertFalse(fixture.defaults.bool(forKey: "showsAgentPrefix.v1"))
        store.exitDemo()
        XCTAssertFalse(store.showsAgentPrefix)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    @MainActor
    func testExpiryNoticesRequireFreshAuthenticatedMatureLongCycleWithSubstantialRemaining() throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        var noticePreferences = NoticePreferences(); noticePreferences.quietEnd = noticePreferences.quietStart
        fixture.defaults.set(try JSONEncoder().encode(noticePreferences), forKey: NoticeCenter.preferencesKey)
        let now = Date()
        let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture/unused.json")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        store.accounts = [account]
        let window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 94, resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-601_200))
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [window])
        var variants: [AccountReading] = []
        var stale = reading; stale.lastSuccessAt = now.addingTimeInterval(-121); variants.append(stale)
        var unauthenticated = reading; unauthenticated.status = .needsAuth; variants.append(unauthenticated)
        var little = reading; little.windows[0].remainingPercent = 19; variants.append(little)
        var unknown = reading; unknown.windows[0].remainingPercent = nil; variants.append(unknown)
        var distant = reading; distant.windows[0].resetsAt = now.addingTimeInterval(172_800); variants.append(distant)
        var shortCycle = reading; shortCycle.windows[0].startsAt = now.addingTimeInterval(-14_400); variants.append(shortCycle)
        var earlyCycle = reading
        earlyCycle.windows[0].startsAt = now
        earlyCycle.windows[0].resetsAt = now.addingTimeInterval(86_400)
        variants.append(earlyCycle)
        for variant in variants {
            store.readings[account.id] = variant
            XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        }
        store.readings[account.id] = reading
        store.accounts[0].enabled = false
        XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        store.accounts[0].enabled = true
        store.isRefreshing = true
        XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        store.isRefreshing = false
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("notice-receipts.json").path))
        // Explicit near-reset thresholds also apply when consumption follows the cycle pace.
        var normalPace = reading
        normalPace.windows[0].remainingPercent = 50
        normalPace.windows[0].startsAt = now.addingTimeInterval(-86_400)
        normalPace.windows[0].resetsAt = now.addingTimeInterval(82_800)
        store.readings[account.id] = normalPace
        XCTAssertNotNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
    }

    @MainActor
    func testExpiryNoticeOncePerCycleAcrossRestartDisabledAndUnselectedQuotas() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        var noticePreferences = NoticePreferences(); noticePreferences.quietEnd = noticePreferences.quietStart
        fixture.defaults.set(try JSONEncoder().encode(noticePreferences), forKey: NoticeCenter.preferencesKey)
        let now = Date()
        let reset = now.addingTimeInterval(3600)
        var account = try fixture.snapshot(name: "Private Fixture Name", accountID: "account-one", windows: [[
            "id": "weekly", "label": "每周", "remainingPercent": 94,
            "startsAt": reset.addingTimeInterval(-604_800).timeIntervalSince1970, "resetsAt": reset.timeIntervalSince1970
        ]])
        account.serviceLabel = "Codex"
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(account)
        XCTAssertTrue(store.expiryAlertsEnabled)
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == account.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: false) }
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        let first = try XCTUnwrap(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        XCTAssertEqual(first.accountName, "邮箱待确认")
        XCTAssertEqual(first.serviceLabel, "Codex")
        XCTAssertEqual(first.windowLabel, "每周")
        XCTAssertEqual(first.remainingPercent, 94)
        XCTAssertEqual(first.resetsAt.timeIntervalSince1970, reset.timeIntervalSince1970, accuracy: 0.000001)
        XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        let data = try Data(contentsOf: fixture.state.appendingPathComponent("notice-receipts.json"))
        let receipts = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(Set(receipts[0].keys), ["key", "retainUntil"])
        XCTAssertFalse(String(data: data, encoding: .utf8)!.contains("Private Fixture Name"))

        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertNil(restored.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        restored.storeInsights.setExpiryAlertsEnabled(false)
        let disabled = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertFalse(disabled.expiryAlertsEnabled)
        let nextCycle = now.addingTimeInterval(604_800)
        restored.readings[account.id]?.lastSuccessAt = nextCycle
        restored.readings[account.id]?.windows[0].startsAt = nextCycle.addingTimeInterval(-601_200)
        restored.readings[account.id]?.windows[0].resetsAt = nextCycle.addingTimeInterval(3600)
        XCTAssertNil(restored.storeInsights.nextNotice(at: nextCycle, only: .useBeforeReset)?.expiry)
        restored.storeInsights.setExpiryAlertsEnabled(true)
        let second = try XCTUnwrap(restored.storeInsights.nextNotice(at: nextCycle, only: .useBeforeReset)?.expiry)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertNil(restored.storeInsights.nextNotice(at: nextCycle, only: .useBeforeReset)?.expiry)
        let newData = try Data(contentsOf: fixture.state.appendingPathComponent("notice-receipts.json"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: newData) as? [[String: Any]])?.count, 2)
    }

    @MainActor
    func testExpiryNoticePrioritizesEarliestResetAndDemoDoesNotConsumeNotice() throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        var noticePreferences = NoticePreferences(); noticePreferences.quietEnd = noticePreferences.quietStart
        fixture.defaults.set(try JSONEncoder().encode(noticePreferences), forKey: NoticeCenter.preferencesKey)
        let now = Date()
        let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture/unused.json")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        store.loadDemo()
        XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("notice-receipts.json").path))
        store.exitDemo()
        store.accounts = [account]
        let later = QuotaWindow(id: "later", label: "较晚", remainingPercent: 94, resetsAt: now.addingTimeInterval(7200), startsAt: now.addingTimeInterval(-597_600))
        let earlier = QuotaWindow(id: "earlier", label: "较早", remainingPercent: 94, resetsAt: now.addingTimeInterval(1800), startsAt: now.addingTimeInterval(-603_000))
        store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [later, earlier])
        XCTAssertEqual(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry?.windowLabel, "较早")
        XCTAssertEqual(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry?.windowLabel, "较晚")
        XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
    }

    @MainActor
    func testCreditsMenuDefaultsOffPreservesWindowSelectionAndShowsExactTooltip() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let account = try fixture.snapshot(name: "Personal", accountID: "account-one", credits: ["remaining": 44_681.125])
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(account)
        let creditMetric = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind == .credits }))
        XCTAssertEqual(creditMetric.windowLabel, "剩余点数")
        XCTAssertFalse(store.menuBarPresenter.menuMetricSelected(creditMetric))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "37%")
        store.menuBarPresenter.setMenuMetric(creditMetric, enabled: true)
        XCTAssertTrue(store.menuBarPresenter.effectiveMenuSelection.contains(MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "37% · 44.7k")
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("剩余点数：44681.125 点"))
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertTrue(restored.menuBarPresenter.menuMetricSelected(creditMetric))
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "37% · 44.7k")
        restored.readings[account.id]?.credits = 0
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "37% · 0")
        XCTAssertTrue(restored.menuBarPresenter.statusItemSnapshot().toolTip.contains("剩余点数：0 点"))
        restored.readings[account.id]?.unlimitedCredits = true
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "37% · ∞")
        XCTAssertTrue(restored.menuBarPresenter.statusItemSnapshot().toolTip.contains("剩余点数：不限量"))
        restored.now = Date().addingTimeInterval(121)
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~37% · ~∞")
        XCTAssertTrue(restored.menuBarPresenter.statusItemSnapshot().toolTip.contains("上次 "))
        restored.accountRegistry.remove(account)
        let savedWindow = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")
        XCTAssertEqual(restored.menuQuotaSelection, [savedWindow], "The seeded preset retains its window; unsaved credits are removed")
        XCTAssertTrue(restored.menuBarPresenter.availableMenuMetrics.isEmpty)
        let removed = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(removed.menuQuotaSelection, [savedWindow])
        XCTAssertEqual(removed.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    @MainActor
    func testCreditsOnlyMenuRequiresExplicitSelectionAndSurvivesFailedRead() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let account = try fixture.snapshot(name: "Credits", accountID: "account-one", windows: [], credits: ["remaining": 0])
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(account)
        let metric = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first)
        XCTAssertEqual(metric.kind, .credits)
        XCTAssertFalse(store.menuBarPresenter.menuMetricSelected(metric))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        store.menuBarPresenter.setMenuMetric(metric, enabled: true)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "0")
        try Data("invalid JSON fixture".utf8).write(to: URL(fileURLWithPath: account.location))
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~0")
        XCTAssertTrue(store.menuBarPresenter.menuMetricSelected(metric))
        XCTAssertEqual(store.menuBarPresenter.availableMenuMetrics, [metric])
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertTrue(restored.menuBarPresenter.menuMetricSelected(metric))
        XCTAssertEqual(restored.menuBarPresenter.availableMenuMetrics, [metric])
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~0")
    }

    @MainActor
    func testMenuPercentSelectionsPreserveOrderPersistenceAndExplicitEmptyChoice() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let first = try fixture.snapshot(name: "Personal", accountID: "account-one", windows: [
            ["id": "weekly", "label": "每周", "remainingPercent": 0],
            ["id": "reserve", "label": "每周", "remainingPercent": 100, "quotaGroup": "reserve", "model": "example-model"]
        ])
        let second = try fixture.snapshot(name: "Work", accountID: "account-two", windows: [["id": "weekly", "remainingPercent": 94]])
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(first)
        try await store.accountRegistry.connect(second)
        XCTAssertNil(store.menuQuotaSelection)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "0%")
        XCTAssertEqual(store.menuBarPresenter.availableMenuMetrics.count, 2)
        XCTAssertTrue(store.menuBarPresenter.effectiveMenuSelection.contains(MenuQuotaMetric.selectionID(accountID: first.id, windowID: "weekly")))
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == second.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == first.id && $0.windowID == "reserve" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "0% · 94%")
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("Reserve"))
        XCTAssertFalse(store.menuBarPresenter.effectiveMenuSelection.contains(MenuQuotaMetric.selectionID(accountID: first.id, windowID: "reserve")))
        XCTAssertEqual(store.readings[first.id]?.windows.map(\.group), ["default", "reserve"])
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("Work"))
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("邮箱待确认"))
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.contains("TokenBar"))
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, store.menuBarPresenter.statusItemSnapshot().accessibilityTitle)
        XCTAssertEqual(restored.menuQuotaSelection, store.menuQuotaSelection)

        for metric in restored.menuBarPresenter.availableMenuMetrics {
            if let metric = restored.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == metric.accountID && $0.windowID == metric.windowID }) { restored.menuBarPresenter.setMenuMetric(metric, enabled: false) }
        }
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertEqual(restored.menuQuotaSelection, [])
        let emptyRestored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(emptyRestored.menuQuotaSelection, [])
        XCTAssertEqual(emptyRestored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    @MainActor
    func testLegacyReserveSelectionStaysSavedButHiddenAcrossRestartFailureAndVisibleEdits() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let account = try fixture.snapshot(name: "Personal", accountID: "one", windows: [
            ["id": "weekly", "remainingPercent": 42],
            ["id": "reserve", "remainingPercent": 100, "quotaGroup": "reserve"]
        ], credits: ["remaining": 123.5])
        let original = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await original.accountRegistry.connect(account)
        let reserveID = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "reserve")
        fixture.defaults.set([reserveID], forKey: "menuQuotaSelection.v1")
        // Simulates a selection saved by a version which exposed Reserve.
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(restored.accounts, [account])
        XCTAssertEqual(restored.menuQuotaSelection, [reserveID])
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().toolTip, "未选择菜单栏额度")
        XCTAssertFalse(restored.menuBarPresenter.availableMenuMetrics.contains { $0.group == "reserve" })
        XCTAssertTrue(restored.rememberedMenuMetrics.contains { $0.id == reserveID && $0.group == "reserve" })
        if let metric = restored.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == account.id && $0.windowID == "weekly" }) { restored.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "42%")
        XCTAssertTrue(restored.menuQuotaSelection?.contains(reserveID) == true)
        let credit = try XCTUnwrap(restored.menuBarPresenter.availableMenuMetrics.first { $0.kind == .credits })
        restored.menuBarPresenter.setMenuMetric(credit, enabled: true)
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "42% · 123.5")
        let selected = try XCTUnwrap(restored.menuQuotaSelection)
        try Data("invalid fixture".utf8).write(to: URL(fileURLWithPath: account.location))
        await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~42% · ~123.5")
        XCTAssertFalse(restored.menuBarPresenter.statusItemSnapshot().toolTip.contains("Reserve"))
        XCTAssertEqual(restored.menuQuotaSelection, selected)
        let afterFailure = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(afterFailure.accounts.map(\.id), [account.id])
        XCTAssertEqual(afterFailure.menuQuotaSelection, selected)
        XCTAssertEqual(afterFailure.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~42% · ~123.5")
        XCTAssertFalse(afterFailure.menuBarPresenter.availableMenuMetrics.contains { $0.group == "reserve" })
        XCTAssertTrue(afterFailure.rememberedMenuMetrics.contains { $0.id == reserveID && $0.group == "reserve" })
        XCTAssertEqual(Set(fixture.defaults.stringArray(forKey: "menuQuotaSelection.v1") ?? []), selected)
    }

    @MainActor
    func testSameWindowChangingToReserveCannotReviveItsRememberedDefaultLabel() async throws {
        for hasPercentage in [true, false] {
            let fixture = try StoreFixture()
            defer { fixture.remove() }
            let account = try fixture.snapshot(name: "Personal", accountID: "one", windows: [["id": "stable-window", "remainingPercent": 37]])
            let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
            try await store.accountRegistry.connect(account)
            if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == account.id && $0.windowID == "stable-window" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
            let selection = store.menuQuotaSelection
            var window: [String: Any] = ["id": "stable-window", "label": "每周", "quotaGroup": "reserve"]
            if hasPercentage { window["remainingPercent"] = 100 }
            else { window["remaining"] = 20; window["unit"] = "tokens" }
            let file = URL(fileURLWithPath: account.location)
            var source = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            source["windows"] = [window]
            try JSONSerialization.data(withJSONObject: source).write(to: file)
            await store.refreshScheduler.refresh()
            XCTAssertEqual(store.readings[account.id]?.windows.first?.group, "reserve")
            XCTAssertTrue(store.menuBarPresenter.availableMenuMetrics.isEmpty)
            XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
            XCTAssertEqual(store.menuQuotaSelection, selection)
            XCTAssertEqual(store.rememberedMenuMetrics.first?.group, "reserve")
            let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
            XCTAssertEqual(restored.accounts.map(\.id), [account.id])
            XCTAssertEqual(restored.menuQuotaSelection, selection)
            XCTAssertTrue(restored.menuBarPresenter.availableMenuMetrics.isEmpty)
            try Data("invalid fixture".utf8).write(to: file)
            await restored.refreshScheduler.refresh()
            XCTAssertTrue(restored.menuBarPresenter.availableMenuMetrics.isEmpty)
            XCTAssertEqual(restored.rememberedMenuMetrics.first?.group, "reserve")
            XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().toolTip, "未选择菜单栏额度")
        }
    }

    @MainActor
    func testHiddenReserveDoesNotBecomeDefaultOrUndoExplicitEmptySelection() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let account = try fixture.snapshot(name: "Reserve only", accountID: "one", windows: [["id": "reserve", "remainingPercent": 100, "quotaGroup": "reserve"]])
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(account)
        XCTAssertNil(store.menuQuotaSelection)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertTrue(store.menuBarPresenter.availableMenuMetrics.isEmpty)
        fixture.defaults.set([String](), forKey: "menuQuotaSelection.v1")
        let empty = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        let other = try fixture.snapshot(name: "Visible", accountID: "two")
        try await empty.accountRegistry.connect(other)
        XCTAssertEqual(empty.menuQuotaSelection, [])
        XCTAssertEqual(empty.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertEqual(empty.accounts.map(\.id), [account.id, other.id])
    }

    @MainActor
    func testExpiredReserveCannotBlankWeeklyAndCreditsMenuValues() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let now = Date()
        let account = try fixture.snapshot(name: "Personal", accountID: "one", windows: [
            ["id": "weekly", "remainingPercent": 42, "resetsAt": now.addingTimeInterval(3600).timeIntervalSince1970],
            ["id": "reserve", "remainingPercent": 100, "quotaGroup": "reserve", "resetsAt": now.addingTimeInterval(-1).timeIntervalSince1970]
        ], credits: ["remaining": 56_000])
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(account)
        store.menuBarPresenter.setMenuMetric(try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first { $0.kind == .credits }), enabled: true)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "42% · 56k")
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("56000 点"))
        XCTAssertEqual(store.readings[account.id]?.windows.count, 2)
        store.readings[account.id]?.status = .stale
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~42% · ~56k")
    }

    @MainActor
    func testReserveCannotConsumeOrPrioritizeExpiryNotice() throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        var noticePreferences = NoticePreferences(); noticePreferences.quietEnd = noticePreferences.quietStart
        fixture.defaults.set(try JSONEncoder().encode(noticePreferences), forKey: NoticeCenter.preferencesKey)
        let now = Date()
        let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture/unused.json")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        store.accounts = [account]
        let reserve = QuotaWindow(id: "reserve", label: "每周", remainingPercent: 100,
            resetsAt: now.addingTimeInterval(60), startsAt: now.addingTimeInterval(-604_740), group: "reserve")
        store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [reserve])
        XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("notice-receipts.json").path))
        let weekly = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 94,
            resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-601_200))
        store.readings[account.id]?.windows.append(weekly)
        let notice = try XCTUnwrap(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        XCTAssertTrue(notice.id.contains("/weekly@"))
        XCTAssertEqual(notice.remainingPercent, 94)
        XCTAssertNil(store.storeInsights.nextNotice(at: now, only: .useBeforeReset)?.expiry)
        XCTAssertEqual(store.readings[account.id]?.windows.map(\.group), ["reserve", "default"])
    }

    @MainActor
    func testMenuChoicesSurviveStaleFailedReadsAndRemovalCleansPreferences() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let account = try fixture.snapshot(name: "Personal", accountID: "account-one")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(account)
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == account.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        let choices = store.menuBarPresenter.availableMenuMetrics
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "37%")
        store.now = Date().addingTimeInterval(121)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~37%")
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("上次 "))
        try Data("invalid JSON fixture".utf8).write(to: URL(fileURLWithPath: account.location))
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~37%")
        XCTAssertEqual(store.menuBarPresenter.availableMenuMetrics, choices)
        XCTAssertTrue(store.menuBarPresenter.effectiveMenuSelection.contains(MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")))
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(restored.menuBarPresenter.availableMenuMetrics, choices)
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~37%")
        // Exercise standalone cleanup after removing the seeded saved references.
        for preset in restored.menuPresets { restored.menuPresetsController.delete(id: preset.id) }
        restored.accountRegistry.remove(account)
        XCTAssertTrue(restored.menuBarPresenter.availableMenuMetrics.isEmpty)
        XCTAssertEqual(restored.menuQuotaSelection, [])
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        let removedRestored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertTrue(removedRestored.menuBarPresenter.availableMenuMetrics.isEmpty)
        XCTAssertEqual(removedRestored.menuQuotaSelection, [])
    }

    @MainActor
    func testConnectPersistsPrivateFilesAndReloadsOnlyConfiguredAccounts() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let config = try fixture.snapshot(name: "Primary", accountID: "account-one")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(config)
        XCTAssertEqual(store.accounts, [config])
        XCTAssertEqual(store.readings[config.id]?.windows.first?.remainingPercent, 37)
        for file in ["accounts.json", "reading-cache.json"] {
            let values = try FileManager.default.attributesOfItem(atPath: fixture.state.appendingPathComponent(file).path)
            XCTAssertEqual((values[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
        let directoryValues = try FileManager.default.attributesOfItem(atPath: fixture.state.path)
        XCTAssertEqual((directoryValues[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let persistence = PersistenceStore(directory: fixture.state)
        guard case .loaded(var cache) = persistence.load(ReadingCache.file) else { return XCTFail("Expected unified cache") }
        let orphanID = UUID()
        cache[orphanID.uuidString] = ReadingCache(sourceSignature: "orphan", reading: AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: Date()))
        try persistence.save(cache, to: ReadingCache.file)
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(restored.accounts, [config])
        XCTAssertEqual(restored.readings[config.id], store.readings[config.id])
        XCTAssertNil(restored.readings[orphanID])
    }

    @MainActor
    func testDifferentSnapshotAliasesCannotDuplicateOneProviderIdentity() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let first = try fixture.snapshot(name: "First", accountID: "same-account")
        let second = try fixture.snapshot(name: "Alias", accountID: "same-account")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(first)
        do { try await store.accountRegistry.connect(second); XCTFail("Expected duplicate identity rejection") }
        catch { XCTAssertEqual(error as? ProviderError, .duplicate) }
        XCTAssertEqual(store.accounts, [first])
        XCTAssertEqual(store.readings.count, 1)
        let restored = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        XCTAssertEqual(restored.accounts, [first])
    }

    @MainActor
    func testDifferentSSHHostsCanConnectSamePathAndSourceAccountID() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let document = try JSONSerialization.data(withJSONObject: ["id": "quota", "status": "connected", "lastSuccessAt": Date().timeIntervalSince1970, "windows": [["remainingPercent": 37]]])
        let client = ProviderClient(sshReader: { _ in document })
        let store = AppStore(directory: fixture.state, client: client, startTimers: false, defaults: fixture.defaults)
        let suffix = UUID().uuidString
        let first = AccountConfig(provider: .snapshot, name: "Host A", method: .snapshotSSH, location: "/srv/quota.json", sourceAccountID: "quota", sshHost: "fixture-a-" + suffix)
        let second = AccountConfig(provider: .snapshot, name: "Host B", method: .snapshotSSH, location: "/srv/quota.json", sourceAccountID: "quota", sshHost: "fixture-b-" + suffix)
        try await store.accountRegistry.connect(first)
        try await store.accountRegistry.connect(second)
        XCTAssertEqual(store.accounts, [first, second])
        XCTAssertNotEqual(store.readings[first.id]?.identityKey, store.readings[second.id]?.identityKey)
        var duplicate = first
        duplicate.id = UUID()
        do { try await store.accountRegistry.connect(duplicate); XCTFail("Same SSH source must remain deduplicated") }
        catch { XCTAssertEqual(error as? ProviderError, .duplicate) }
    }

    @MainActor
    func testOneHTTPSEndpointCanDistinguishAccountsByBearerAndStableIdentity() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove(); StoreURLProtocol.handler = nil }
        let first = AccountConfig(provider: .snapshot, name: "Personal", method: .snapshotURL, location: "https://quota.example.test/usage")
        let second = AccountConfig(provider: .snapshot, name: "Work", method: .snapshotURL, location: first.location)
        let duplicate = AccountConfig(provider: .snapshot, name: "Duplicate", method: .snapshotURL, location: first.location)
        let tokens = [first.id.uuidString: "fixture-personal", second.id.uuidString: "fixture-work", duplicate.id.uuidString: "fixture-personal"]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StoreURLProtocol.self]
        let client = ProviderClient(sessionConfiguration: configuration, credentialReader: { _, account in
            guard let token = tokens[account ?? ""] else { throw ProviderError.needsAuth }
            return Data(token.utf8)
        }, credentialKeychain: OAuthFakeKeychain())
        let base: [String: Any] = ["id": "quota", "status": "connected", "lastSuccessAt": Date().timeIntervalSince1970, "windows": [["remainingPercent": 37]]]
        var bodies: [String: Data] = [:]
        for token in ["fixture-personal", "fixture-work"] {
            var object = base
            object["identity"] = ["provider": "example", "accountID": token]
            bodies["Bearer " + token] = try JSONSerialization.data(withJSONObject: object)
        }
        StoreURLProtocol.handler = { proto in
            proto.complete(data: bodies[proto.request.value(forHTTPHeaderField: "Authorization") ?? ""]!)
        }
        let store = AppStore(directory: fixture.state, client: client, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(first)
        try await store.accountRegistry.connect(second)
        XCTAssertEqual(store.accounts, [first, second])
        do { try await store.accountRegistry.connect(duplicate); XCTFail("A matching provider identity must still be rejected") }
        catch { XCTAssertEqual(error as? ProviderError, .duplicate) }

        // Without a distinguishable identity, different Bearers must not imply
        // separate balances at a shared endpoint/account ID.
        let fallbackData = try JSONSerialization.data(withJSONObject: base)
        StoreURLProtocol.handler = { $0.complete(data: fallbackData) }
        let fallbackStore = AppStore(directory: fixture.directory.appendingPathComponent("fallback-state"), client: client, startTimers: false, defaults: fixture.defaults)
        try await fallbackStore.accountRegistry.connect(first)
        do { try await fallbackStore.accountRegistry.connect(second); XCTFail("Ambiguous source identity must stay deduplicated") }
        catch { XCTAssertEqual(error as? ProviderError, .duplicate) }
        XCTAssertEqual(fallbackStore.accounts, [first])
    }

    @MainActor
    func testFailedConfigurationSaveDoesNotPartiallyConnectAccount() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let config = try fixture.snapshot(name: "Primary", accountID: "account-one")
        // A regular file at the storage directory blocks creation without
        // changing filesystem permissions or any production configuration.
        try Data("fixture".utf8).write(to: fixture.state)
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        do { try await store.accountRegistry.connect(config); XCTFail("Expected save failure") }
        catch { /* The observable state must remain transactional on any storage error. */ }
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.readings.isEmpty)
        XCTAssertEqual(try String(contentsOf: fixture.state), "fixture")
    }

    @MainActor
    func testRefreshFailureDoesNotReplayPreviousPositiveBalance() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let config = try fixture.snapshot(name: "Primary", accountID: "account-one")
        let store = AppStore(directory: fixture.state, startTimers: false, defaults: fixture.defaults)
        try await store.accountRegistry.connect(config)
        try Data("invalid JSON fixture".utf8).write(to: URL(fileURLWithPath: config.location))
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.readings[config.id]?.status, .unavailable)
        XCTAssertNil(store.readings[config.id]?.lastSuccessAt)
        XCTAssertTrue(store.readings[config.id]?.windows.isEmpty == true)
        XCTAssertNil(store.readings[config.id]?.identityKey)
        XCTAssertFalse(store.isRefreshing)
        XCTAssertNotNil(store.lastRefresh)
    }

    @MainActor
    func testInFlightRefreshCannotOverwriteNewDemoRevision() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove(); StoreURLProtocol.handler = nil }
        let requestStarted = expectation(description: "Fixture request started")
        var pending: StoreURLProtocol?
        StoreURLProtocol.handler = { proto in pending = proto; requestStarted.fulfill() }
        let config = try fixture.codex()
        let store = AppStore(directory: fixture.state, client: mockClient(), startTimers: false, defaults: fixture.defaults)
        store.accounts = [config]
        let presetFile = fixture.state.appendingPathComponent("menu-presets.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: presetFile.path), "Unknown initial selection defers preset seeding")
        let refresh = Task { await store.refreshScheduler.refresh() }
        await fulfillment(of: [requestStarted], timeout: 5)
        store.loadDemo()
        let demoIDs = store.accounts.map(\.id)
        pending?.complete()
        await refresh.value
        XCTAssertTrue(store.isDemo)
        XCTAssertEqual(store.accounts.map(\.id), demoIDs)
        XCTAssertEqual(Set(store.readings.keys), Set(demoIDs))
        XCTAssertNil(store.readings[config.id])
        let files = (try? FileManager.default.contentsOfDirectory(atPath: fixture.state.path)) ?? []
        XCTAssertTrue(files.isEmpty, "An obsolete refresh must not seed presets or write account/reading state")
        XCTAssertFalse(store.isRefreshing)
    }

    @MainActor
    func testOverlappingRefreshesQueueOneFollowUpRequest() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove(); StoreURLProtocol.handler = nil }
        let requestStarted = expectation(description: "Fixture request started")
        var pending: StoreURLProtocol?
        var requests = 0
        StoreURLProtocol.handler = { proto in
            requests += 1
            if requests == 1 { pending = proto; requestStarted.fulfill() }
            else { proto.complete() }
        }
        let config = try fixture.codex()
        let store = AppStore(directory: fixture.state, client: mockClient(), startTimers: false, defaults: fixture.defaults)
        store.accounts = [config]
        let old = Date().addingTimeInterval(-600)
        store.now = old
        store.readings[config.id] = AccountReading(status: .connected, checkedAt: old, lastSuccessAt: old, windows: [QuotaWindow(id: "quota", label: "额度", remainingPercent: 70)])
        let first = Task { await store.refreshScheduler.refresh() }
        await fulfillment(of: [requestStarted], timeout: 5)
        XCTAssertGreaterThan(store.now, old.addingTimeInterval(590))
        XCTAssertEqual(store.readings[config.id]?.displayStatus(at: store.now), .stale)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~70%")
        store.now = old
        await store.refreshScheduler.refresh()
        XCTAssertGreaterThan(store.now, old.addingTimeInterval(590))
        XCTAssertEqual(requests, 1)
        pending?.complete()
        await first.value
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(store.readings[config.id]?.status, .connected)
        XCTAssertFalse(store.isRefreshing)
    }

    private func mockClient() -> ProviderClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StoreURLProtocol.self]
        return ProviderClient(sessionConfiguration: configuration, credentialReader: { _, _ in throw ProviderError.needsAuth }, credentialKeychain: OAuthFakeKeychain())
    }
}

private struct StoreFixture {
    let directory: URL
    let defaults: UserDefaults
    private let defaultsSuite: String
    var state: URL { directory.appendingPathComponent("state") }

    init(showsAgentPrefix: Bool? = false) throws {
        defaultsSuite = "TokenBarTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: defaultsSuite)!
        if let showsAgentPrefix { defaults.set(showsAgentPrefix, forKey: "showsAgentPrefix.v1") }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-AppStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    func remove() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: defaultsSuite)
    }
    func snapshot(name: String, accountID: String, windows: [[String: Any]] = [["id": "weekly", "remainingPercent": 37]], credits: [String: Any]? = nil) throws -> AccountConfig {
        let file = directory.appendingPathComponent("snapshot-\(UUID().uuidString).json")
        var object: [String: Any] = ["id": name, "status": "connected", "lastSuccessAt": Date().timeIntervalSince1970,
                                    "identity": ["provider": "codex", "accountID": accountID], "windows": windows]
        if let credits { object["credits"] = credits }
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return AccountConfig(provider: .snapshot, name: name, method: .snapshotFile, location: file.path)
    }
    func codex() throws -> AccountConfig {
        let file = directory.appendingPathComponent("credential-fixture.json")
        try Data(#"{"tokens":{"access_token":"fake-fixture-credential","account_id":"test-account"}}"#.utf8).write(to: file)
        return AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: file.path)
    }
}

private final class StoreURLProtocol: URLProtocol {
    static var handler: ((StoreURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handler?(self) }
    override func stopLoading() {}
    func complete(data: Data = Data(#"{"account_id":"test-account","rate_limit":{"primary_window":{"used_percent":30}}}"#.utf8)) {
        guard let client, let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: data)
        client.urlProtocolDidFinishLoading(self)
    }
}
