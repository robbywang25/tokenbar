import AppKit
import SwiftUI
import XCTest
@testable import TokenBar

final class CalendarRedesignTests: XCTestCase {
    private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
    private func calendar(_ zone: String) -> Calendar {
        ResetCalendarDates.calendar(timeZone: TimeZone(identifier: zone)!)
    }
    private func account(_ service: String) -> AccountConfig {
        AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile,
                      location: "/fixture/unused.json", serviceLabel: service)
    }

    func testCalendarUsesFullGrokBuildNameWithoutChangingGrokBotOrMenuPrefix() throws {
        let native = AccountConfig(provider: .grok, name: "Local", method: .grokCLI, location: "/fixture/grok")
        let now = instant("2026-12-12T03:00:00Z")
        let cases = [(native, "Grok Build"), (account("Grok"), "Grok Build"),
                     (account("Grok Build"), "Grok Build"), (account("grok build 2"), "Grok Build 2"),
                     (account("Grok Bot"), "GrokBot"), (account("GrokBot 3"), "GrokBot 3"),
                     (account("Claude Code"), "Claude")]
        for (config, expected) in cases {
            let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 63,
                                      resetsAt: now.addingTimeInterval(3_600))],
                resetHistory: [QuotaResetRecord(id: "weekly", label: "每周", group: "default",
                                                resetsAt: now.addingTimeInterval(-3_600))])
            let model = ResetCalendarModel(accounts: [config], readings: [config.id: reading], now: now, identity: { $0.name })
            XCTAssertEqual(model.events.map(\.service), [expected, expected])
            XCTAssertEqual(model.upcomingDays(calendar: calendar("UTC")).flatMap(\.events).map(\.service), [expected])
        }
        XCTAssertEqual(native.menuAgentPrefix, "Grok")
        XCTAssertEqual(account("Grok Build 2").menuAgentPrefix, "Grok 2")
    }

    func testAgendaCrossesMonthAndYearAndGroupsBySelectedTimeZone() throws {
        let config = account("Codex")
        let now = instant("2026-12-31T12:00:00Z")
        let times = ["2026-12-31T17:00:00Z", "2026-12-31T12:00:00Z", "2026-12-31T14:00:00Z",
                     "2027-02-14T03:00:00Z", "2026-12-01T14:00:00Z"].map(instant)
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: times.enumerated().map { QuotaWindow(id: "quota-\($0.offset)", label: "每周",
                                                          remainingPercent: 62, resetsAt: $0.element) })
        let model = ResetCalendarModel(accounts: [config], readings: [config.id: reading], now: now, identity: { $0.name })
        let singapore = model.upcomingDays(calendar: calendar("Asia/Singapore"))
        let utc = model.upcomingDays(calendar: calendar("UTC"))
        XCTAssertEqual(singapore.map { $0.events.count }, [1, 1, 1])
        XCTAssertEqual(utc.map { $0.events.count }, [2, 1])
        XCTAssertEqual(singapore.flatMap(\.events).map(\.resetsAt), [times[2], times[0], times[3]])
        XCTAssertEqual(utc.flatMap(\.events), singapore.flatMap(\.events))
        XCTAssertEqual(model.events.count, 5, "An agenda does not discard the month's historical entries.")
    }

    func testRepeatedHourPreservesAbsoluteOrderAndDistinctCountdowns() throws {
        let zone = calendar("America/Los_Angeles")
        let now = instant("2026-11-01T08:15:00Z")
        let first = instant("2026-11-01T08:30:00Z"), second = instant("2026-11-01T09:30:00Z")
        let config = account("Codex")
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [
            QuotaWindow(id: "late", label: "额度", remainingPercent: 62, resetsAt: second),
            QuotaWindow(id: "early", label: "额度", remainingPercent: 62, resetsAt: first)
        ])
        let model = ResetCalendarModel(accounts: [config], readings: [config.id: reading], now: now, identity: { $0.name })
        let events = try XCTUnwrap(model.upcomingDays(calendar: zone).first).events
        XCTAssertEqual(events.map { $0.resetTime(calendar: zone) }, ["01:30", "01:30"])
        XCTAssertEqual(events.map { $0.agendaDetail(at: now, calendar: zone) }, ["15 分钟后", "1 小时 15 分钟后"])
        XCTAssertNotEqual(events[0].calendarHelp(at: now, calendar: zone), events[1].calendarHelp(at: now, calendar: zone))
    }

    func testAgendaAndMonthShareFiltersAndStaleReadingsNeverClaimLiveCountdowns() throws {
        let now = instant("2026-12-12T02:00:00Z")
        let zone = calendar("Asia/Singapore")
        let coding = account("Codex"), chat = account("Gemini Web")
        var reading = AccountReading(status: .stale, checkedAt: now, lastSuccessAt: now.addingTimeInterval(-900),
            windows: [
                QuotaWindow(id: "five_hour", label: "5 小时", remainingPercent: 42, resetsAt: now.addingTimeInterval(60)),
                QuotaWindow(id: "week", label: "每周", remainingPercent: 42, resetsAt: now.addingTimeInterval(600)),
                QuotaWindow(id: "expired", label: "每月", remainingPercent: 42, resetsAt: now)
            ], category: "coding")
        let codingReading = reading
        reading.category = "chat"
        for hideExpired in [false, true] {
            let model = ResetCalendarModel(accounts: [coding, chat], readings: [coding.id: codingReading, chat.id: reading],
                now: now, codingOnly: true, showFiveHour: false, hideExpired: hideExpired, identity: { $0.name })
            let future = model.upcomingDays(calendar: zone).flatMap(\.events)
            XCTAssertEqual(future, model.events.filter { $0.resetsAt > now })
            XCTAssertEqual(future.map(\.id.windowID), ["week"])
            XCTAssertEqual(future.first?.resetTime(calendar: zone), "~10:10")
            XCTAssertEqual(future.first?.agendaDetail(at: now, calendar: zone), "上次 09:45")
            XCTAssertEqual(model.events.count, hideExpired ? 1 : 2)
        }
    }

    func testLongHistoryResolvesIdentityOnceAndRetainsEveryRow() {
        let now = instant("2026-12-12T02:00:00Z"), config = account("Codex")
        let records = (0..<400).map { index in
            QuotaResetRecord(id: "window", label: "额度", group: "default",
                resetsAt: now.addingTimeInterval(-Double(index) * 3_600))
        }
        var history = ResetCalendarHistory()
        history.accounts[config.id] = .init(sourceSignature: AccountEmail.sourceSignature(config), archived: records)
        var resolutions = 0
        let model = ResetCalendarModel(accounts: [config], readings: [:], history: history, now: now) {
            resolutions += 1
            return $0.name
        }
        XCTAssertEqual(model.events.count, records.count)
        XCTAssertEqual(resolutions, 1)
        XCTAssertTrue(model.upcomingDays(calendar: calendar("UTC")).isEmpty)
    }

    @MainActor
    func testSwitchingFromMonthToAgendaHidesExpiredWithoutChangingPreferences() throws {
        let app = NSApplication.shared
        let key = "accessibilityEnhancedUserInterface"
        try XCTSkipUnless(app.responds(to: NSSelectorFromString("isAccessibilityEnhancedUserInterface"))
                          && app.responds(to: NSSelectorFromString("setAccessibilityEnhancedUserInterface:")))
        let original = app.value(forKey: key)
        app.setValue(true, forKey: key)
        defer { app.setValue(original, forKey: key) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.CalendarSwitch." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        defer {
            store.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let config = account("Codex")
        store.accounts = [config]
        store.calendarTimeZoneID = "UTC"
        store.now = instant("2026-12-12T02:00:00Z")
        store.setReading(AccountReading(status: .connected, checkedAt: store.now, lastSuccessAt: store.now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 50, resetsAt: store.now)]), for: config)
        let host = NSHostingView(rootView: ResetCalendarView(store: store, selectedDate: .constant(store.now)))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 980, height: 800),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        func find(_ text: String, in node: NSObject) -> AnyObject? {
            for field in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
                where node.responds(to: NSSelectorFromString(field)) {
                if node.value(forKey: field) as? String == text { return node }
            }
            guard node.responds(to: NSSelectorFromString("accessibilityChildren")),
                  let children = node.value(forKey: "accessibilityChildren") as? [NSObject] else { return nil }
            for child in children {
                if let match = find(text, in: child) { return match }
            }
            return nil
        }
        func press(_ title: String) throws {
            let button = try XCTUnwrap(find(title, in: window))
            // A hidden AppKit segment can report false even after dispatching
            // its action. Verify both actual view transitions below.
            _ = button.accessibilityPerformPress?()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
        }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertNotNil(find("2026 年 12 月", in: window))
        XCTAssertNil(find("暂无未来重置", in: window))
        try press("未来清单")
        XCTAssertNil(find("2026 年 12 月", in: window))
        XCTAssertNotNil(find("暂无未来重置", in: window))
        XCTAssertFalse(store.calendarHideExpired)
        try press("月历")
        XCTAssertNil(find("暂无未来重置", in: window))
        XCTAssertNotNil(find("本月 1 项重置", in: window))
        XCTAssertEqual(store.calendarTimeZoneID, "UTC")
    }

    @MainActor
    func testNativeCalendarAndAgendaFitCompactAndWideWindows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.CalendarRedesign." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        defer {
            store.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        store.now = instant("2026-12-12T02:00:00Z")
        store.calendarTimeZoneID = "Asia/Singapore"
        for (service, local, time, label, stale) in [
            ("Codex 1", "studio", "2026-12-12T03:30:00Z", "5 小时", false),
            ("Claude Code", "research", "2026-12-12T10:15:00Z", "每周", false),
            ("Grok Build", "code", "2026-12-13T00:00:00Z", "每周", false),
            ("Cursor", "design", "2026-12-15T18:00:00Z", "其他模型", false),
            ("Codex 2", "team", "2026-12-16T06:40:00Z", "每周", false),
            ("Gemini", "lab", "2026-12-17T13:20:00Z", "每日", true),
            ("Claude Code", "docs", "2026-12-21T08:30:00Z", "每周", false),
            ("Codex 3", "personal", "2026-12-30T16:00:00Z", "每月", false),
            ("Cursor", "product", "2027-01-05T02:00:00Z", "其他模型", false)
        ] {
            let config = account(service)
            store.accounts.append(config)
            var reading = AccountReading(status: stale ? .stale : .connected, checkedAt: store.now,
                lastSuccessAt: store.now.addingTimeInterval(stale ? -720 : 0),
                windows: [QuotaWindow(id: "window", label: label, remainingPercent: 72, resetsAt: instant(time))],
                email: local + "@example.com")
            if local == "studio" || local == "code" || local == "docs" {
                let date = local == "studio" ? "2026-12-01T08:00:00Z"
                    : local == "code" ? "2026-12-04T02:30:00Z" : "2026-12-09T14:10:00Z"
                reading.resetHistory = [QuotaResetRecord(id: "past", label: "每周", group: "default", resetsAt: instant(date))]
            }
            store.setReading(reading, for: config)
        }
        for mode in [ResetCalendarView.Mode.month, .agenda] {
            for width in [980.0, 440.0] {
                try render(store, mode: mode, width: width, dark: false)
            }
            try render(store, mode: mode, width: 980, dark: true)
        }
    }

    @MainActor
    private func render(_ store: AppStore, mode: ResetCalendarView.Mode, width: CGFloat, dark: Bool) throws {
        _ = NSApplication.shared
        let content = ResetCalendarView(store: store, selectedDate: .constant(store.now), initialMode: mode)
            .padding(16).frame(width: width).background(PanelStyle.background)
            .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 800),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        XCTAssertEqual(size.width, width, accuracy: 0.5)
        XCTAssertTrue(size.height.isFinite && size.height > 300)
        window.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(host.fittingSize.height, size.height, accuracy: 1)
        XCTAssertFalse(window.isVisible)
        guard let path = ProcessInfo.processInfo.environment["TOKENBAR_CALENDAR_PREVIEW_DIR"], !path.isEmpty else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = (mode == .month ? "calendar" : "agenda") + (dark ? "-dark" : width < 600 ? "-compact" : "")
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
