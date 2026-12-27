import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import TokenBar

final class DashboardLayoutTests: XCTestCase {
    @MainActor
    func testProviderCollapseAndSearchRevealMatchesWithoutChangingAccountState() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let restore = try enableAccessibility()
        defer { restore() }
        let store = fixture.makeStore()
        defer { store.stop() }
        fixture.populate(store, crowded: false, stale: false)
        let before = store.accounts
        let selection = store.menuBarPresenter.effectiveMenuSelection
        let panel = DashboardPanelState()
        let host = NSHostingView(rootView: DashboardView(store: store, panel: panel))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        func find(_ text: String) -> AnyObject? { elements(window).first { name($0).contains(text) } }
        func press(_ label: String) throws {
            let item = try XCTUnwrap(find(label), label)
            XCTAssertEqual(item.accessibilityPerformPress?(), true)
            _ = try layout(host)
        }
        _ = try layout(host)
        try press("OpenAI，15 个账号")
        XCTAssertNil(find("account-0@example.test"))
        XCTAssertNotNil(find("account-1@example.test"))
        try press("搜索账号")
        let field = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSTextField }.first(where: \.isEditable))
        field.stringValue = "account-0@"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        _ = try layout(host)
        XCTAssertNotNil(find("account-0@example.test"))
        XCTAssertEqual(store.accounts, before)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, selection)
        XCTAssertTrue(store.accountRegistry.disabledAccounts.isEmpty)
    }

    @MainActor
    func testRedesignedDashboardWithRealPanelControlsAndWideWindow() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let store = fixture.makeStore()
        defer { store.stop() }
        let base = Date(timeIntervalSince1970: 1_797_047_100)
        store.now = base
        store.lastRefresh = base
        let labels = ["Codex 1", "Codex 2", "Claude Code 1", "Claude Code 2", "Gemini", "Grok Build"]
        let mail = ["studio", "personal", "research", "work", "product", "design"]
        store.accounts = labels.enumerated().map { i, label in
            AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile,
                          location: "/synthetic/unused-\(i)", sourceAccountID: "fixture-\(i)", serviceLabel: label)
        }
        let values = [76.0, 24, 8, 82, 69, 42]
        for (index, account) in store.accounts.enumerated() {
            let observed = index == 3 ? base.addingTimeInterval(-1800) : base
            let windows = [
                QuotaWindow(id: "five", label: "5 小时", remainingPercent: values[index],
                            resetsAt: base.addingTimeInterval(Double(index + 1) * 2300)),
                QuotaWindow(id: "week", label: "每周", remainingPercent: Double(90 - index * 12),
                            resetsAt: base.addingTimeInterval(Double(index + 1) * 86_400))
            ]
            store.setReading(AccountReading(status: .connected, checkedAt: base, lastSuccessAt: observed,
                windows: windows, credits: index == 0 ? 1240 : nil, email: mail[index] + "@example.com",
                planName: index == 0 ? "ChatGPT Pro 200" : index == 2 ? "Max 5x" : nil), for: account)
        }
        store.menuBarPresenter.rememberMenuChoices()
        store.storeInsights.toggleFavorite(store.accounts[0])
        XCTAssertEqual(store.dashboardAccountList.groups.first { $0.id == "anthropic" }?.freshCount, 1)
        XCTAssertEqual(DashboardCardLayout.columnCount(width: 420), 1)
        XCTAssertEqual(DashboardCardLayout.columnCount(width: 940), 2)
        XCTAssertEqual(DashboardCardLayout.columnCount(width: 1280), 3)
        for (title, width, dark) in [("overview", 440, false), ("overview-dark", 440, true), ("overview-wide", 984, false)] {
            let panel = DashboardPanelState()
            let size = CGSize(width: width, height: width == 440 ? 620 : 760)
            let host = NSHostingView(rootView: DashboardView(store: store, panel: panel, fillsWindow: width > 440))
            let window = hiddenWindow(hosting: host, size: size)
            defer { window.contentView = nil; window.close() }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertLessThanOrEqual(document.frame.width, size.width + 0.5)
            XCTAssertEqual(host.frame.size, size)
            if width > 440 { XCTAssertLessThan(document.frame.height, 720) }
            try preview(host, name: title)
        }
    }

    @MainActor
    func testSearchOnlyMatchesPresentedFieldsAndUpdatesCountsWithoutChangingOtherSurfaces() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let store = fixture.makeStore()
        defer { store.stop() }
        fixture.populate(store, crowded: false, stale: false)
        let first = store.accounts[0]
        store.readings[first.id]?.planName = "ChatGPT Pro 200"
        store.accountRegistry.rememberAccountEmails()
        store.storeInsights.toggleFavorite(first)
        store.accounts[2].enabled = false
        let original = store.menuBarPresenter.statusItemSnapshot().accessibilityTitle
        let originalPreferences = store.insightPreferences
        let originalWidget = store.widgetSnapshot(at: store.now)
        let match = store.dashboardAccountList(matching: "  ACCOUNT-0@   codex  20X  ")
        XCTAssertEqual(match.count(for: .all), 1)
        XCTAssertEqual(match.count(for: .favorites), 1)
        XCTAssertEqual(match.count(for: .attention), 1)
        XCTAssertEqual(match.groups.flatMap(\.accounts), [first])
        XCTAssertEqual(store.dashboardAccountList(matching: " OpenAI ").count(for: .all), 14)
        for query in ["account-2@", "unused-0.json", "fixture-0", "Synthetic", "Pro 200", first.id.uuidString] {
            XCTAssertEqual(store.dashboardAccountList(matching: query).count(for: .all), 0, query)
        }
        XCTAssertEqual(store.dashboardAccountList(matching: "  ").count(for: .all), 29)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, original)
        XCTAssertEqual(store.insightPreferences, originalPreferences)
        XCTAssertEqual(store.widgetSnapshot(at: store.now), originalWidget)

        store.readings[first.id] = AccountReading(status: .unavailable, checkedAt: store.now)
        XCTAssertEqual(store.dashboardAccountList(matching: "account-0@").count(for: .all), 1)
        store.accounts[0].location += ".new"
        XCTAssertEqual(store.dashboardAccountList(matching: "account-0@").count(for: .all), 0)
    }

    @MainActor
    func testSearchFieldFiltersActualCardsAndCanClearOrCancelWithoutResizing() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = fixture.makeStore()
        defer { store.stop() }
        fixture.populate(store, crowded: false, stale: false)
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        func find(_ text: String) -> AnyObject? {
            elements(window).first { name($0).contains(text) }
        }
        func press(_ text: String) throws {
            let button = try XCTUnwrap(find(text), text)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            _ = try layout(host)
        }
        _ = try layout(host)
        try preview(host, name: "accounts")
        try press("搜索账号")
        let field = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSTextField }.first(where: \.isEditable))
        func enter(_ text: String) throws {
            field.stringValue = text
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
            _ = try layout(host)
        }
        try enter("account-1@")
        XCTAssertNotNil(find("account-1@example.test"))
        XCTAssertNil(find("account-0@example.test"))
        try preview(host, name: "search")
        try enter("missing@example.test")
        XCTAssertNotNil(find("当前筛选中没有匹配的账号"))
        try press("清除搜索")
        XCTAssertNotNil(find("account-0@example.test"))
        try press("取消搜索")
        XCTAssertNotNil(find("菜单栏组合"))
        XCTAssertNil(find("取消搜索"))
    }

    @MainActor
    func testUnlimitedCardSuppressesAlertsInExpandedQuotaRow() throws {
        let fixture = try DashboardLayoutFixture(); defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility(); defer { restoreAccessibility() }
        let store = fixture.makeStore(); defer { store.stop() }
        fixture.populate(store, crowded: false, stale: false)
        let account = try XCTUnwrap(store.accounts.first)
        store.accounts = [account]
        var quota = QuotaWindow(id: "week", label: "每周", remainingPercent: 94,
            resetsAt: store.now.addingTimeInterval(3600), startsAt: store.now.addingTimeInterval(-601200), unlimited: false)
        store.readings = [account.id: AccountReading(status: .connected, checkedAt: store.now,
            lastSuccessAt: store.now, windows: [quota])]
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        _ = try layout(host)
        let disclosure = try XCTUnwrap(elements(window).first { name($0).contains("已折叠") })
        XCTAssertEqual(disclosure.accessibilityPerformPress?(), true)
        _ = try layout(host)
        XCTAssertTrue(elements(window).contains { name($0).contains("已展开") })
        XCTAssertTrue(elements(window).contains { name($0).contains("即将重置") },
                      "The same finite quota must show the alert, or the check below proves nothing.")
        quota.unlimited = true
        store.readings[account.id]?.windows = [quota]
        _ = try layout(host)
        XCTAssertTrue(elements(window).contains { name($0).contains("已展开") })
        XCTAssertTrue(elements(window).contains { name($0).contains("不限量") })
        XCTAssertFalse(elements(window).contains { name($0).contains("即将重置") })
    }

    @MainActor
    func testCollapsedCardExposesForecastAccessibilityAndRemovesItWhenStaleOrExpanded() throws {
        let fixture = try DashboardLayoutFixture(); defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility(); defer { restoreAccessibility() }
        let store = fixture.makeStore(); defer { store.stop() }
        fixture.populate(store, crowded: false, stale: false)
        let account = try XCTUnwrap(store.accounts.first)
        store.accounts = [account]
        let now = store.now
        let trend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3_600), to: now,
            bucketSeconds: 300, balancePoints: (0...5).map { index in
                QuotaBalancePoint(at: now.addingTimeInterval(Double(index - 5) * 120),
                    remaining: Double(95 - index), connect: index > 0)
            }, totalUsed: 5, coverageSeconds: 600, observedAt: now)
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 90,
                resetsAt: now.addingTimeInterval(21_600), usageTrend: trend)])
        store.readings = [account.id: reading]
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        _ = try layout(host)
        func find(_ text: String) -> AnyObject? {
            elements(window).first { name($0).contains(text) }
        }
        let label = "每周，按最近速度约 3 小时后用完，预计早于下次重置"
        XCTAssertNotNil(find(label), "The actual collapsed card must expose its estimate and window to VoiceOver.")
        XCTAssertNotNil(find("已折叠"))
        store.now = now.addingTimeInterval(120)
        _ = try layout(host)
        XCTAssertNil(find("按最近速度"))
        store.now = now
        _ = try layout(host)
        XCTAssertNotNil(find(label))
        let disclosure = try XCTUnwrap(find("已折叠"))
        XCTAssertEqual(disclosure.accessibilityPerformPress?(), true)
        _ = try layout(host)
        XCTAssertNotNil(find("已展开"))
        XCTAssertNil(find("按最近速度"), "The compact estimate belongs only to the collapsed card.")
    }

    @MainActor
    func testDeferredFilterActionCannotChangeTheNextProfile() async throws {
        let local = try DashboardLayoutFixture(), god = try DashboardLayoutFixture()
        defer { local.remove(); god.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = local.makeStore()
        defer { store.stop() }
        local.populate(store, crowded: false, stale: false)
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        _ = try layout(host)
        let filter = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSSegmentedControl }.first { control in
            (0..<control.segmentCount).contains { control.label(forSegment: $0)?.contains("关注") == true }
        })
        let favorites = try XCTUnwrap((0..<filter.segmentCount).first { filter.label(forSegment: $0)?.contains("关注") == true })
        filter.selectedSegment = favorites
        XCTAssertTrue(filter.sendAction(filter.action, to: filter.target))
        XCTAssertEqual(store.insightPreferences.filter, .all, "The segmented action is deferred to the next actor turn.")
        // Reload synchronously so the queued picker action still belongs to
        // the old generation when it gets its first main-actor turn.
        store.reloadProfile(StoreProfile(directory: god.state, defaults: god.defaults))
        await Task.yield()
        _ = try layout(host)
        XCTAssertEqual(store.insightPreferences.filter, .all)
        let saved = god.defaults.data(forKey: "quotaInsightPreferences.v1")
        XCTAssertNil(saved, "The stale action must not write preferences into the new profile.")
    }

    @MainActor
    func testProfileSwitchDiscardsReminderDraftBeforeSavingIntoAnotherProfile() async throws {
        let local = try DashboardLayoutFixture(), god = try DashboardLayoutFixture()
        defer { local.remove(); god.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = local.makeStore()
        defer { store.stop() }
        var localPreferences = store.insightPreferences
        localPreferences.thresholds = [33, 17]; localPreferences.expiryHours = 6
        store.storeInsights.updateInsightPreferences(localPreferences)
        let godStore = god.makeStore()
        var godPreferences = godStore.insightPreferences
        godPreferences.thresholds = [71, 29]; godPreferences.expiryHours = 48
        godStore.storeInsights.updateInsightPreferences(godPreferences)
        godStore.stop()
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.035))
            host.layoutSubtreeIfNeeded()
        }
        func find(_ text: String) -> AnyObject? {
            elements(window).first { name($0).contains(text) }
        }
        func press(_ text: String, line: UInt = #line) throws {
            let button = try XCTUnwrap(find(text), text, line: line)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, text, line: line)
            settle()
        }
        settle()
        try press("提醒")
        try press("提醒设置")
        XCTAssertNotNil(find("保存提醒设置"))
        XCTAssertNotNil(find("33, 17"))

        await store.switchProfile(to: StoreProfile(directory: god.state, defaults: god.defaults))
        settle()
        XCTAssertNil(find("保存提醒设置"), "Switching profiles must unmount the previous profile's draft.")
        XCTAssertEqual(store.insightPreferences, godPreferences)
        try press("提醒")
        try press("提醒设置")
        XCTAssertNotNil(find("71, 29"))
        XCTAssertNil(find("33, 17"))
        try press("保存提醒设置")
        XCTAssertEqual(store.insightPreferences, godPreferences)

        await store.switchProfile(to: StoreProfile(directory: local.state, defaults: local.defaults))
        settle()
        XCTAssertNil(find("保存提醒设置"))
        XCTAssertEqual(store.insightPreferences, localPreferences)
        try press("提醒")
        try press("提醒设置")
        XCTAssertNotNil(find("33, 17"))
        try press("保存提醒设置")
        XCTAssertEqual(store.insightPreferences, localPreferences)
    }

    @MainActor
    func testCalendarDisplaysEverySameDayItemWithoutSelectionOrHorizontalOverflow() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let store = fixture.makeStore()
        fixture.populate(store, crowded: true, stale: false)
        store.accounts = Array(store.accounts.prefix(6))
        let ids = Set(store.accounts.map(\.id))
        store.readings = store.readings.filter { ids.contains($0.key) }.mapValues {
            var value = $0
            value.windows = Array(value.windows.prefix(2))
            // Keep the fixture in the month shown on first opening, independent
            // of when this test runs. All twelve items share one calendar cell.
            value.windows = value.windows.map { window in
                var window = window; window.resetsAt = Date(); return window
            }
            return value
        }
        let full = store.readings
        store.readings = full.mapValues { value in
            var value = value; value.windows = []; return value
        }
        let size = DashboardSection.calendar.panelSize()
        let host = NSHostingView(rootView: DashboardView(store: store, initialSection: .calendar))
        let window = hiddenWindow(hosting: host, size: size)
        defer { window.contentView = nil; window.close() }
        let empty = try layout(host, expectedSize: size)
        store.readings = full
        let populated = try layout(host, expectedSize: size)
        XCTAssertGreaterThan(populated.documentSize.height, empty.documentSize.height + 200,
                             "Inline items must expand the day immediately, without a day-selection action.")
        for _ in 0..<5 { assertSameGeometry(populated, try layout(host, expectedSize: size)) }
    }

    @MainActor
    func testReopenedPanelRestoresSectionAndExpandedAccountsFromPanelState() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let store = fixture.makeStore()
        fixture.populate(store, crowded: false, stale: false)
        let panel = DashboardPanelState()
        panel.section = .calendar
        panel.expandedAccounts = [store.accounts[0].id]
        // The menu-bar root mounts a new DashboardView each time the panel
        // opens; its initial state must come from the surviving panel state.
        let view = DashboardView(store: store, panel: panel)
        let size = DashboardSection.calendar.panelSize()
        let host = NSHostingView(rootView: view)
        let window = hiddenWindow(hosting: host, size: size)
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, size.width, accuracy: 1)
        XCTAssertEqual(host.fittingSize.height, size.height, accuracy: 1)
    }

    @MainActor
    func testCodexCardShowsPermittedUsageEvenWhenWeeklyRemainingIsZero() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = fixture.makeStore()
        fixture.populate(store, crowded: false, stale: false)
        let account = try XCTUnwrap(store.accounts.first)
        store.accounts = [account]
        func reading(ordinaryAllowed: Bool) throws -> AccountReading {
            let raw: [String: Any] = [
                "rate_limit": ["allowed": ordinaryAllowed, "primary_window": ["used_percent": 100, "limit_window_seconds": 604800]],
                "credits": ["has_credits": true, "balance": "42", "overage_limit_reached": false],
                "spend_control": ["reached": false]
            ]
            return try ProviderClient.parseCodex(JSONSerialization.data(withJSONObject: raw), at: store.now)
        }
        store.readings = [account.id: try reading(ordinaryAllowed: true)]
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        func find(_ text: String) -> AnyObject? {
            elements(window).first { name($0).contains(text) }
        }
        _ = try layout(host)
        XCTAssertNotNil(find("剩余 0%"))
        XCTAssertNotNil(find("套餐可用"))
        XCTAssertNil(find("预计使用 Points"))
        store.readings[account.id] = try reading(ordinaryAllowed: false)
        _ = try layout(host)
        XCTAssertNotNil(find("预计使用 Points"))
        let disclosure = try XCTUnwrap(find("已折叠"))
        XCTAssertEqual(disclosure.accessibilityPerformPress?(), true)
        _ = try layout(host)
        XCTAssertNotNil(find("预计使用 Points"))
        for (stage, title) in [
            (CodexUsageStage.reserve, "套餐和 Points 均不可用"),
            (.exhausted, "无可用路径"),
            (.unconfirmed, "使用路径待确认")
        ] {
            store.readings[account.id]?.codexUsageStage = stage
            _ = try layout(host)
            XCTAssertNotNil(find(title))
            XCTAssertNil(find("预计使用 Points"))
        }
        store.readings[account.id] = try reading(ordinaryAllowed: false)
        store.now = store.now.addingTimeInterval(121)
        _ = try layout(host)
        XCTAssertNil(find("预计使用 Points"))
        XCTAssertNotNil(find(ReadingStatus.stale.title))
    }

    @MainActor
    func testCardExposesIndependentReadingsAndPinsOnlyTheChosenMetric() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = fixture.makeStore()
        fixture.populate(store, crowded: false, stale: false)
        let account = try XCTUnwrap(store.accounts.first)
        store.accounts = [account]
        var reading = try XCTUnwrap(store.readings[account.id])
        reading.windows = [
            QuotaWindow(id: "five", label: "5 小时", remainingPercent: 7),
            QuotaWindow(id: "week", label: "每周", remainingPercent: 81,
                        resetsAt: store.now.addingTimeInterval(453_600), startsAt: store.now.addingTimeInterval(-151_200)),
            QuotaWindow(id: "messages", label: "消息", remainingPercent: nil, remaining: 123, unit: "messages"),
            QuotaWindow(id: "unlimited", label: "无限计划", remainingPercent: nil, unlimited: true),
            QuotaWindow(id: "unknown", label: "未知窗口", remainingPercent: nil),
            QuotaWindow(id: "reserve", label: "隐藏窗口", remainingPercent: 9, group: "reserve")
        ]
        reading.credits = 48
        store.readings = [account.id: reading]
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        _ = try layout(host)
        func find(_ text: String) -> AnyObject? {
            elements(window).first { name($0).contains(text) }
        }

        XCTAssertNotNil(find("5 小时，剩余 7%"))
        XCTAssertNotNil(find("每周，剩余 81%，刻度为采样时的匀速余量 75%，实际多 6 个百分点"))
        XCTAssertNotNil(find("消息，剩余 123 messages"))
        XCTAssertNotNil(find("无限计划，不限量"))
        XCTAssertNotNil(find("未知窗口，—"))
        XCTAssertNil(find("隐藏窗口"))
        reading.status = .stale
        store.readings[account.id] = reading
        _ = try layout(host)
        XCTAssertNotNil(find("每周，剩余 ~81%"))
        XCTAssertNotNil(find(AccountReadingPresentation(reading: reading, at: store.now).observation()!))
        XCTAssertNil(find("匀速余量"))

        let disclosure = try XCTUnwrap(find("已折叠"))
        XCTAssertEqual(disclosure.accessibilityPerformPress?(), true)
        _ = try layout(host)
        XCTAssertNotNil(find("~81%"), "Expanded and compact cards must expose the same retained value.")
        let pin = try XCTUnwrap(elements(window).first {
            let title = name($0)
            return title.contains("在菜单栏显示 ") && title.contains(" 每周")
        })
        let previous = store.menuBarPresenter.effectiveMenuSelection
        let selected = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "week")
        XCTAssertFalse(previous.contains(selected))
        XCTAssertEqual(pin.accessibilityPerformPress?(), true)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, previous.union([selected]))
        _ = try layout(host)
        let unpin = try XCTUnwrap(elements(window).first {
            let title = name($0)
            return title.contains("从菜单栏移除 ") && title.contains(" 每周")
        })
        XCTAssertEqual(unpin.accessibilityPerformPress?(), true)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, previous)
    }

    @MainActor
    func testOpeningAWindowAnalysisPreservesTheSourceListAndManualSelection() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = fixture.makeStore()
        fixture.populate(store, crowded: false, stale: false)
        store.accounts = Array(store.orderedAccounts.prefix(8))
        let account = try XCTUnwrap(store.accounts.last)
        let now = store.now
        let trend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3600), to: now, bucketSeconds: 300,
            balancePoints: [QuotaBalancePoint(at: now.addingTimeInterval(-600), remaining: 91, connect: false),
                            QuotaBalancePoint(at: now, remaining: 71, connect: true)],
            totalUsed: 20, coverageSeconds: 600, observedAt: now)
        let first = QuotaWindow(id: "first", label: "每周", remainingPercent: 89, model: "Alpha")
        let target = QuotaWindow(id: "second", label: "每周", remainingPercent: 71, model: "Beta", usageTrend: trend)
        var reading = try XCTUnwrap(store.readings[account.id])
        reading.windows = [first, target]
        store.readings[account.id] = reading
        let saved = QuotaAnalysisSelection(accountID: store.accounts[0].id.uuidString, windowKey: "prior-window")
        saved.save(to: store.preferences)

        var hostWindow: NSWindow?
        let host = NSHostingView(rootView: DashboardView(store: store, onPanelSizeChange: { size in
            hostWindow?.setContentSize(size)
        }))
        let window = hiddenWindow(hosting: host)
        hostWindow = window
        defer { hostWindow = nil; window.contentView = nil; window.close() }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.035))
            host.layoutSubtreeIfNeeded()
        }
        func find(_ text: String) -> AnyObject? {
            elements(window).first { name($0).contains(text) }
        }
        func press(_ text: String, line: UInt = #line) throws {
            let button = try XCTUnwrap(find(text), text, line: line)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, text, line: line)
            settle()
        }
        settle()
        let sourceScroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
        func pressRecap(_ title: String, line: UInt = #line) throws {
            // The account list stays mounted underneath. Scroll the analysis
            // document to its final recap rows so LazyVGrid materializes the
            // actual buttons on macOS versions that omit offscreen AX nodes.
            let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSScrollView }
                .filter { $0 !== sourceScroll }.max { $0.contentSize.height < $1.contentSize.height }, line: line)
            let document = try XCTUnwrap(scroll.documentView, line: line)
            let deadline = Date().addingTimeInterval(2)
            repeat {
                let y = document.isFlipped ? max(0, document.bounds.maxY - scroll.contentSize.height) : 0
                scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle()
            } while find(title) == nil && Date() < deadline
            try press(title, line: line)
        }
        let document = try XCTUnwrap(sourceScroll.documentView)
        sourceScroll.contentView.scroll(to: CGPoint(x: 0, y: document.frame.height - sourceScroll.contentSize.height))
        sourceScroll.reflectScrolledClipView(sourceScroll.contentView)
        settle()
        let offset = sourceScroll.documentVisibleRect.minY
        XCTAssertGreaterThan(offset, 50)
        try press("每周 · Beta，剩余 71%")
        XCTAssertEqual(host.fittingSize.width, DashboardSection.analysis.panelSize().width, accuracy: 1)
        XCTAssertNotNil(find("每周 · Beta，1 小时剩余额度趋势"))
        XCTAssertEqual(QuotaAnalysisSelection.load(from: store.preferences), saved)
        reading.windows = [first]
        store.readings[account.id] = reading
        settle()
        XCTAssertNotNil(find("这个账号或额度窗口当前未提供读数"))
        // A refresh can return the same window in a different array position.
        reading.windows = [target, first]
        store.readings[account.id] = reading
        settle()
        XCTAssertNotNil(find("每周 · Beta，1 小时剩余额度趋势"))
        try press("返回账号")
        XCTAssertEqual(host.fittingSize.width, DashboardSection.accounts.panelSize().width, accuracy: 1)
        XCTAssertTrue(descendants(of: host).contains { $0 === sourceScroll })
        XCTAssertEqual(sourceScroll.documentVisibleRect.minY, offset, accuracy: 1)

        let disclosure = try XCTUnwrap(elements(window).first {
            name($0).contains(store.accountRegistry.accountIdentityLabel(account)) && name($0).contains("已折叠")
        })
        XCTAssertEqual(disclosure.accessibilityPerformPress?(), true)
        settle()
        try press("分析 每周 · Beta")
        XCTAssertNotNil(find("每周 · Beta，1 小时剩余额度趋势"))
        try pressRecap(store.accountRegistry.accountIdentityLabel(account) + "，每周 · Alpha，查看用量分析")
        let manualSelection = QuotaAnalysisSelection(accountID: account.id.uuidString,
                                                    windowKey: try XCTUnwrap(QuotaWindowSemantics(first)).selectionKey)
        XCTAssertEqual(QuotaAnalysisSelection.load(from: store.preferences), manualSelection)
        try press("返回账号")
        XCTAssertNotNil(find("分析 每周 · Beta"))

        store.now = Date()
        store.loadDemo()
        settle()
        sourceScroll.contentView.scroll(to: .zero)
        sourceScroll.reflectScrolledClipView(sourceScroll.contentView)
        settle()
        try press("每周，剩余 32%")
        let demoAccount = try XCTUnwrap(store.accounts.first { $0.provider == .claude })
        try pressRecap(store.accountRegistry.accountIdentityLabel(demoAccount) + "，5 小时，查看用量分析")
        XCTAssertEqual(QuotaAnalysisSelection.load(from: store.preferences), manualSelection,
                       "Exploring a demo window must leave the real profile's manual choice intact.")
    }

    func testDistinctBrandPresentationsForGoogleGeminiAntigravityAndTodayAI() {
        func account(_ id: String, _ service: String) -> AccountConfig {
            AccountConfig(provider: .snapshot, name: service, method: .snapshotFile,
                          location: "/synthetic.json", sourceAccountID: id, serviceLabel: service)
        }
        let googleWeb = DashboardView.accountPresentation(for: account("gemini-web", "Gemini Web 1"))
        let googleCLI = DashboardView.accountPresentation(for: account("gemini-cli", "Gemini CLI"))
        let googleAPI = DashboardView.accountPresentation(for: account("gemini-api", "Gemini API"))
        let agy = DashboardView.accountPresentation(for: account("antigravity-2", "Antigravity 2"))
        let todayCN = DashboardView.accountPresentation(for: account("today-cn", "TodayAI 中国版"))
        let todayGlobal = DashboardView.accountPresentation(for: account("today-global", "TodayAI 全球版"))
        let fallback = DashboardView.accountPresentation(for: account("custom", "Custom Agent"))

        XCTAssertEqual(googleWeb.symbol, "sparkles")
        XCTAssertEqual(googleCLI.symbol, "chevron.left.forwardslash.chevron.right")
        XCTAssertEqual(googleAPI.symbol, "cpu")
        XCTAssertEqual(agy.symbol, "diamond")
        XCTAssertEqual(todayCN.symbol, "sun.max")
        XCTAssertEqual(todayGlobal.symbol, "sun.max")
        XCTAssertNotEqual(googleWeb.color, agy.color)
        XCTAssertNotEqual(googleWeb.color, todayCN.color)
        XCTAssertNotEqual(agy.color, todayCN.color)
        XCTAssertNotEqual(googleWeb.color, fallback.color)
        XCTAssertNotEqual(agy.color, fallback.color)
        XCTAssertNotEqual(todayCN.color, fallback.color)
        XCTAssertEqual(Set([googleWeb.symbol, googleCLI.symbol, googleAPI.symbol, agy.symbol, todayCN.symbol, fallback.symbol]).count, 6)
    }

    @MainActor
    func testAccountCanBeDisabledFromDetailsAndReenabledInSettings() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = fixture.makeStore()
        defer { store.stop() }
        fixture.populate(store, crowded: false, stale: false)
        let account = try XCTUnwrap(store.accounts.first)
        store.accounts = [account]
        let identity = store.accountRegistry.accountIdentityLabel(account)
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        func find(_ text: String) -> AnyObject? {
            elements(window).first { name($0).contains(text) }
        }
        func press(_ text: String, line: UInt = #line) throws {
            let button = try XCTUnwrap(find(text), text, line: line)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, text, line: line)
            _ = try layout(host)
        }
        _ = try layout(host)
        try press("已折叠")
        XCTAssertNotNil(find("关闭此账号"))
        try press("关闭此账号")
        XCTAssertTrue(store.accountRegistry.enabledAccounts.isEmpty)
        XCTAssertEqual(store.accountRegistry.disabledAccounts.map(\.id), [account.id])
        XCTAssertNotNil(store.readings[account.id], "Disabling must retain the cached reading.")
        XCTAssertFalse(store.visibleDashboardAccounts.contains { $0.id == account.id })
        XCTAssertNil(find("添加第一个账号"))
        XCTAssertNil(find(identity), "Paused identities must stay out of the dashboard.")
        XCTAssertNotNil(find("已暂停采集"))
        XCTAssertNil(find("已修改"))
        XCTAssertFalse(store.accountRegistry.hasRefreshableConnections)
        try preview(host, name: "paused")
        try press("管理已关闭账号")
        XCTAssertNotNil(find("已关闭账号"))
        XCTAssertNotNil(find("菜单栏提醒"))
        XCTAssertNotNil(find("临近重置且仍有余量"))
        XCTAssertNotNil(find("重置前提醒"))
        XCTAssertNotNil(find("剩余至少 20%"))
        XCTAssertNil(find("显示 Agent 前缀"))
        try press("重新启用 " + identity)
        XCTAssertEqual(store.accountRegistry.enabledAccounts.map(\.id), [account.id])
        XCTAssertTrue(store.accountRegistry.disabledAccounts.isEmpty)
        XCTAssertTrue(store.accountRegistry.hasRefreshableConnections)
    }

    @MainActor
    func testThirtyAccountDashboardKeepsFiniteStableGeometryAcrossRepeatedLayouts() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let store = fixture.makeStore()
        fixture.populate(store, crowded: true, stale: false)
        let presetsURL = fixture.state.appendingPathComponent("menu-presets.json")
        let seededPresets = try Data(contentsOf: presetsURL)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.state.path), ["menu-presets.json"])
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }

        let first = try layout(host)
        XCTAssertEqual(store.accounts.count, 30)
        XCTAssertEqual(store.accountRegistry.accountIdentityLabel(store.accounts[0]), fixture.longEmail(index: 0))
        XCTAssertGreaterThan(first.documentSize.height, Self.panelSize.height,
                             "The test must lay out the actual overflowing account list, not just its fixed outer frame.")
        let started = ProcessInfo.processInfo.systemUptime
        for _ in 0..<20 {
            host.needsLayout = true
            let next = try layout(host)
            assertSameGeometry(first, next)
            // A coarse runaway guard, not a machine-speed benchmark. The known
            // failure spends minutes repeatedly laying out an unchanged popover.
            if ProcessInfo.processInfo.systemUptime - started > 30 {
                XCTFail("Twenty unchanged layouts exceeded a generous 30-second runaway budget.")
                break
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.state.path), ["menu-presets.json"])
        XCTAssertEqual(try Data(contentsOf: presetsURL), seededPresets,
                       "Rendering must not modify the preset state created during upgrade seeding.")
    }

    @MainActor
    func testDashboardSettlesAfterMetricEmailAndFreshnessUpdates() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let store = fixture.makeStore()
        fixture.populate(store, crowded: false, stale: false)
        let presetsURL = fixture.state.appendingPathComponent("menu-presets.json")
        let seededPresets = try Data(contentsOf: presetsURL)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.state.path), ["menu-presets.json"])
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        let compact = try layout(host)

        fixture.populate(store, crowded: true, stale: false)
        let crowded = try layout(host)
        XCTAssertGreaterThan(crowded.documentSize.height, compact.documentSize.height,
                             "Published changes must reach the hosted dashboard and produce additional metric rows.")
        fixture.populate(store, crowded: true, stale: true)
        let stale = try layout(host)
        XCTAssertTrue(store.readings.values.allSatisfy { !$0.isFresh(at: store.now) })
        XCTAssertGreaterThan(stale.documentSize.height, crowded.documentSize.height,
                             "Stale rows add status text, exercising a second real content-height change.")

        let started = ProcessInfo.processInfo.systemUptime
        for cycle in 0..<12 {
            let isCrowded = cycle % 3 != 0
            let isStale = cycle % 3 == 2
            fixture.populate(store, crowded: isCrowded, stale: isStale)
            let updated = try layout(host)
            let expected = isStale ? stale : isCrowded ? crowded : compact
            assertSameGeometry(expected, updated)
            host.needsLayout = true
            assertSameGeometry(updated, try layout(host))
            if ProcessInfo.processInfo.systemUptime - started > 30 {
                XCTFail("Repeated data changes exceeded a generous 30-second runaway budget.")
                break
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.state.path), ["menu-presets.json"])
        XCTAssertEqual(try Data(contentsOf: presetsURL), seededPresets,
                       "Rendering must not modify the preset state created during upgrade seeding.")
    }

    @MainActor
    func testPresetSwitcherExposesModifiedSaveActionAndKeepsCompactGeometry() throws {
        let fixture = try DashboardLayoutFixture()
        defer { fixture.remove() }
        let restoreAccessibility = try enableAccessibility()
        defer { restoreAccessibility() }
        let store = fixture.makeStore()
        defer { store.stop() }
        fixture.populate(store, crowded: false, stale: false)
        store.menuPresetsController.saveActive()
        XCTAssertFalse(store.menuPresetsController.isModified)
        let host = NSHostingView(rootView: DashboardView(store: store))
        let window = hiddenWindow(hosting: host)
        defer { window.contentView = nil; window.close() }
        _ = try layout(host)
        func presetValue() throws -> String? {
            let switcher = try XCTUnwrap(elements(window).first { name($0).contains("菜单栏组合") } as? NSObject)
            return switcher.value(forKey: "accessibilityValue") as? String
        }
        XCTAssertEqual(try presetValue(), "工作")
        XCTAssertNil(elements(window).first { name($0).contains("保存到工作") })

        let metric = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first { !store.menuBarPresenter.menuMetricSelected($0) })
        store.menuBarPresenter.setMenuMetric(metric, enabled: true)
        _ = try layout(host)
        XCTAssertTrue(store.menuPresetsController.isModified)
        XCTAssertEqual(try presetValue(), "工作，已修改")
        let save = try XCTUnwrap(elements(window).first { name($0).contains("保存到工作") })
        XCTAssertEqual(save.accessibilityPerformPress?(), true)
        _ = try layout(host)
        XCTAssertFalse(store.menuPresetsController.isModified)
        XCTAssertEqual(try presetValue(), "工作")
        XCTAssertEqual(MenuPresetReferences.resolvedSelection(try XCTUnwrap(store.menuPresetsController.active).selection, store: store),
                       store.menuBarPresenter.effectiveMenuSelection)
        XCTAssertNil(elements(window).first { name($0).contains("保存到工作") })
        XCTAssertEqual(host.fittingSize, Self.panelSize)
        store.menuPresetsController.delete(id: try XCTUnwrap(store.activeMenuPresetID))
        _ = try layout(host)
        XCTAssertEqual(try presetValue(), "未选择")
    }

    @MainActor
    private func enableAccessibility() throws -> () -> Void {
        // SwiftUI builds its semantic tree on demand. Enable it only for the
        // test host process, including in CI where no VoiceOver client is attached.
        let app = NSApplication.shared
        let axKey = "accessibilityEnhancedUserInterface"
        try XCTSkipUnless(app.responds(to: NSSelectorFromString("isAccessibilityEnhancedUserInterface"))
                          && app.responds(to: NSSelectorFromString("setAccessibilityEnhancedUserInterface:")),
                          "This AppKit test host cannot enable its accessibility tree.")
        let original = app.value(forKey: axKey)
        app.setValue(true, forKey: axKey)
        return { app.setValue(original, forKey: axKey) }
    }

    // SwiftUI accessibility nodes implement the Objective-C selectors
    // without necessarily conforming to NSAccessibilityProtocol.
    @MainActor
    private func elements(_ root: AnyObject) -> [AnyObject] {
        guard let object = root as? NSObject, object.responds(to: NSSelectorFromString("accessibilityChildren")) else { return [root] }
        let children = object.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
        return [root] + children.flatMap(elements)
    }
    @MainActor
    private func name(_ node: AnyObject) -> String {
        guard let object = node as? NSObject else { return "" }
        return ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { key in
            object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) as? String : nil
        }.joined(separator: " ")
    }

    private static let panelSize = CGSize(width: 440, height: 620)

    @MainActor
    private func preview(_ host: NSHostingView<DashboardView>, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["TOKENBAR_DASHBOARD_PREVIEW_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }

    private struct Geometry {
        let fittingSize: CGSize
        let documentSize: CGSize
    }

    @MainActor
    private func hiddenWindow(hosting host: NSHostingView<DashboardView>, size: CGSize = CGSize(width: 440, height: 620)) -> NSWindow {
        // AppKit does not finish ScrollView document layout without a window.
        // This test-owned window is never ordered front or activated.
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        XCTAssertFalse(window.isVisible)
        return window
    }

    @MainActor
    private func layout(_ host: NSHostingView<DashboardView>, expectedSize: CGSize = CGSize(width: 440, height: 620),
                        file: StaticString = #filePath, line: UInt = #line) throws -> Geometry {
        // Drive a local, hidden AppKit view tree. No window is shown and no
        // button action, provider refresh, or real application's UI is invoked.
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSScrollView }.first,
                                  "The real SwiftUI ScrollView must be instantiated.", file: file, line: line)
        // The test controls only its hidden scroll view. A legacy scrollbar can
        // otherwise reserve 17 points after scrolling begins and change the
        // expected document width independently of the card layout under test.
        scroll.scrollerStyle = .overlay
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        let fitting = host.fittingSize
        // SwiftUI may recreate/configure the scroller during the transaction.
        // Apply the fixture style after it settles, then tile immediately.
        scroll.scrollerStyle = .overlay
        scroll.tile()
        host.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(scroll.documentView, file: file, line: line)
        let size = document.frame.size
        for view in descendants(of: host) + [host] {
            XCTAssertTrue(view.frame.origin.x.isFinite && view.frame.origin.y.isFinite &&
                          view.frame.width.isFinite && view.frame.height.isFinite,
                          "Non-finite frame in hosted dashboard: \(type(of: view))", file: file, line: line)
            XCTAssertGreaterThanOrEqual(view.frame.width, 0, file: file, line: line)
            XCTAssertGreaterThanOrEqual(view.frame.height, 0, file: file, line: line)
        }
        XCTAssertEqual(host.frame.width, expectedSize.width, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(host.frame.height, expectedSize.height, accuracy: 0.5, file: file, line: line)
        XCTAssertTrue(fitting.width.isFinite && fitting.height.isFinite, file: file, line: line)
        XCTAssertEqual(fitting.width, expectedSize.width, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(fitting.height, expectedSize.height, accuracy: 0.5, file: file, line: line)
        XCTAssertGreaterThan(size.width, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(size.width, expectedSize.width + 0.5, file: file, line: line)
        XCTAssertGreaterThan(size.height, 0, file: file, line: line)
        return Geometry(fittingSize: fitting, documentSize: size)
    }

    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func assertSameGeometry(_ expected: Geometry, _ actual: Geometry,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.fittingSize.width, expected.fittingSize.width, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(actual.fittingSize.height, expected.fittingSize.height, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(actual.documentSize.width, expected.documentSize.width, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(actual.documentSize.height, expected.documentSize.height, accuracy: 0.5, file: file, line: line)
    }
}

private struct DashboardLayoutFixture {
    let state: URL
    let defaults: UserDefaults
    private let suite: String
    private let now = Date(timeIntervalSince1970: 1_791_633_600)
    private let ids = (0..<30).map { _ in UUID() }

    init() throws {
        suite = "TokenBar.DashboardLayoutTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        state = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-DashboardLayoutTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: state)
    }

    @MainActor
    func makeStore() -> AppStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DashboardNoNetworkProtocol.self]
        let client = ProviderClient(sessionConfiguration: configuration,
            credentialReader: { _, _ in
                XCTFail("Dashboard layout must not read Keychain credentials.")
                throw ProviderError.needsAuth
            }, credentialKeychain: OAuthFakeKeychain(), sshReader: { _ in
                XCTFail("Dashboard layout must not start SSH.")
                throw ProviderError.unavailable
            })
        return AppStore(directory: state, client: client, startTimers: false, defaults: defaults)
    }

    func longEmail(index: Int) -> String {
        "account-\(index)-" + String(repeating: "long", count: 12) + "@" +
        String(repeating: "workspace", count: 6) + "." + String(repeating: "example", count: 6) + ".test"
    }

    @MainActor
    func populate(_ store: AppStore, crowded: Bool, stale: Bool) {
        store.now = now
        let accounts = ids.enumerated().map { index, id in
            AccountConfig(id: id, provider: .snapshot, name: "Synthetic \(index)", method: .snapshotFile,
                          location: state.appendingPathComponent("unused-\(index).json").path,
                          sourceAccountID: "fixture-\(index)", serviceLabel: index % 2 == 0 ? "Codex" : "Claude Code")
        }
        store.accounts = accounts
        store.readings = Dictionary(uniqueKeysWithValues: accounts.enumerated().map { index, account in
            let windows = (0..<(crowded ? 10 : 1)).map { metric in
                QuotaWindow(id: "window-\(metric)", label: metric == 0 ? "5 小时" : "第 \(metric) 个模型每周额度",
                    remainingPercent: Double((index * 7 + metric * 11) % 101),
                    resetsAt: now.addingTimeInterval(172_800), startsAt: now.addingTimeInterval(-432_000),
                    group: metric == 9 ? "reserve" : metric > 5 ? "additional" : "default")
            }
            let observed = stale ? now.addingTimeInterval(-180) : now
            let reading = AccountReading(status: .connected, checkedAt: observed, lastSuccessAt: observed,
                windows: windows, credits: crowded ? 1_234_567.89 : nil,
                resetCardsAvailable: crowded ? 12 : nil,
                email: crowded ? longEmail(index: index) : "account-\(index)@example.test",
                detail: stale ? "来源读数已过期，等待数据源更新。" : "",
                planName: crowded ? "Synthetic multi-model subscription" : nil)
            return (account.id, reading)
        })
        store.menuBarPresenter.rememberMenuChoices()
    }
}

private final class DashboardNoNetworkProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Dashboard layout must not issue network requests.")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
