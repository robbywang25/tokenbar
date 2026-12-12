import AppKit
import SwiftUI
import XCTest
@testable import TokenBar

final class SettingsRedesignTests: XCTestCase {
    @MainActor
    func testThresholdParserIsSharedAndRejectsInvalidOrExcessiveInput() {
        XCTAssertEqual(NoticeRuleEditor.parsedThresholds(" 35， 18,9 "), [35, 18, 9])
        XCTAssertEqual(NoticeRuleEditor.parsedThresholds("99 60 30 10 1"), [99, 60, 30, 10, 1])
        for value in ["", " ", "0", "100", "-3", "1,2,3,4,5,6", "1.5", "10, x"] {
            XCTAssertNil(NoticeRuleEditor.parsedThresholds(value), value)
        }
    }

    func testTransportSelectionValidatesWithoutFetchingOrReusingHiddenFields() {
        var source = ConnectionDraft(.snapshot, method: .snapshotURL)
        XCTAssertFalse(source.isComplete)
        for url in ["http://example.test/", "https://example.test/x?user=1", "https://example.test/#details"] {
            source.location = url
            XCTAssertFalse(source.isComplete)
            XCTAssertNotNil(source.validationError)
        }
        source.location = "https://example.test/usage"
        source.sourceAccountID = "slot-2"
        source.secret = "fixture"
        XCTAssertTrue(source.isComplete)
        XCTAssertEqual(source.config.sourceAccountID, "slot-2")
        source.discoversAccounts = true
        XCTAssertEqual(source.config.sourceAccountID, "")
        source = ConnectionDraft(source.provider, method: .snapshotSSH)
        XCTAssertTrue(source.secret.isEmpty)
        XCTAssertFalse(source.isComplete)
        source.sshHost = "my-host"
        source.location = "usage.json"
        XCTAssertFalse(source.isComplete)
        source.location = "/var/usage.json"
        XCTAssertTrue(source.isComplete)
        XCTAssertEqual(source.config.sshHost, "my-host")
        XCTAssertTrue(ConnectionDraft(.codex).isComplete)
        XCTAssertEqual(ConnectionDraft(.claude).method, .keychain)
        XCTAssertEqual(ConnectionDraft(.claude, method: .localFile).config.location, ProviderKind.claude.defaultPath)
    }

    func testInboxGroupsByConfiguredCalendarAcrossDSTAndFiltersWithoutChangingHistory() throws {
        let account = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: "/fixture")
        let calendar = ResetCalendarDates.calendar(timeZone: try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles")))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-09T07:05:00Z"))
        let events: [QuotaInsightEvent] = [
            .init(id: "early", accountID: account.id, identity: "test", kind: .reset, createdAt: now.addingTimeInterval(-83_400)),
            .init(id: "recent", accountID: account.id, identity: "test", kind: .low, createdAt: now),
            .init(id: "before", accountID: account.id, identity: "test", kind: .authentication, createdAt: now.addingTimeInterval(-600)),
            .init(id: "removed", accountID: UUID(), identity: "test", kind: .low, createdAt: now)
        ]
        let rows = QuotaInsightRow.make(events: events, accounts: [account])
        let all = InsightDay.groups(rows, kind: nil, calendar: calendar)
        XCTAssertEqual(all.map { $0.title(at: now, calendar: calendar) }, ["今天", "昨天", "3 月 7 日"])
        XCTAssertEqual(all.flatMap { $0.rows.map(\.id) }, ["recent", "before", "early"])
        XCTAssertEqual(InsightDay.groups(rows, kind: .low, calendar: calendar).first?.rows.map(\.id), ["recent"])
        XCTAssertTrue(InsightDay.groups(rows, kind: .expiry, calendar: calendar).isEmpty)
        XCTAssertEqual(rows.map(\.id), ["early", "recent", "before"])
    }

    @MainActor
    func testHiddenSettingsInboxAndConnectAtPanelWidth() throws {
        let app = NSApplication.shared
        let key = "accessibilityEnhancedUserInterface"
        try XCTSkipUnless(app.responds(to: NSSelectorFromString("isAccessibilityEnhancedUserInterface")) &&
                          app.responds(to: NSSelectorFromString("setAccessibilityEnhancedUserInterface:")))
        let original = app.value(forKey: key)
        app.setValue(true, forKey: key)
        defer { app.setValue(original, forKey: key) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "SettingsRedesignTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        defer { store.stop() }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-12T07:30:00Z"))
        store.now = now
        store.setCalendarTimeZone("Asia/Singapore")
        let a = AccountConfig(provider: .codex, name: "Personal", method: .localFile, location: "/fixture")
        let b = AccountConfig(provider: .claude, name: "Studio", method: .localFile, location: "/other")
        store.accounts = [a, b]
        let window = QuotaWindow(id: "week", label: "每周", remainingPercent: 8)
        store.readings = [
            a.id: AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [window], email: "studio@example.com"),
            b.id: AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [window], email: "personal@example.com")
        ]
        store.insightState.events = [
            .init(id: "today1", accountID: a.id, identity: "fixture", windowID: "week", kind: .low, createdAt: now.addingTimeInterval(-600), remaining: 8, threshold: 10),
            .init(id: "today2", accountID: b.id, identity: "fixture", windowID: "week", kind: .reset, createdAt: now.addingTimeInterval(-10_800)),
            .init(id: "yesterday1", accountID: a.id, identity: "fixture", kind: .expiry, createdAt: now.addingTimeInterval(-72_000), deadline: now.addingTimeInterval(7200)),
            .init(id: "yesterday2", accountID: b.id, identity: "fixture", kind: .authentication, createdAt: now.addingTimeInterval(-86_400))
        ]
        store.insightState.readAt = now
        for dark in [false, true] {
            for tab in ["设置", "提醒"] {
                let host = NSHostingView(rootView: DashboardView(store: store))
                let window = hidden(host, dark: dark)
                defer { window.contentView = nil; window.close() }
                settle(host)
                let button = try XCTUnwrap(find(tab, in: window), tab)
                XCTAssertEqual(button.accessibilityPerformPress?(), true)
                settle(host)
                let isSettings = tab == "设置"
                for label in isSettings ? ["登录时启动", "本机趋势记录", "菜单栏提醒"] : ["提醒设置", "今天", "昨天"] {
                    XCTAssertNotNil(find(label, in: window), label)
                }
                try capture(host, name: isSettings ? "settings" : "notices", dark: dark)
                if !isSettings {
                    XCTAssertNotNil(find("15:20", in: window), "Afternoon times must stay unambiguous.")
                    try select("余量不足", in: host)
                    XCTAssertNotNil(find("studio@example.com", in: window))
                    XCTAssertNil(find("personal@example.com", in: window))
                    XCTAssertEqual(store.insightState.events.count, 4)
                    try select("全部", in: host, alsoContaining: "余量不足")
                    XCTAssertNotNil(find("personal@example.com", in: window))
                }
            }
            let host = NSHostingView(rootView: ConnectView(store: store))
            let window = hidden(host, dark: dark, height: 510)
            defer { window.contentView = nil; window.close() }
            settle(host)
            for label in ["一键扫描接入", "验证并添加", "登录凭据文件"] {
                XCTAssertNotNil(find(label, in: window), label)
            }
            try capture(host, name: "connect", dark: dark)
            try select("JSON", in: host)
            XCTAssertNotNil(find("额度 JSON 文件", in: window))
            try select("HTTPS", in: host)
            XCTAssertNotNil(find("Bearer Token", in: window))
            XCTAssertNil(find("一键扫描接入", in: window))
            try select("SSH", in: host)
            XCTAssertNotNil(find("SSH 主机别名", in: window))
            XCTAssertNil(find("Bearer Token", in: window))
            try select("Claude", in: host)
            XCTAssertNotNil(find("钥匙串服务名称", in: window))
        }
    }

    @MainActor private func select(_ label: String, in host: NSView, alsoContaining marker: String? = nil) throws {
        func segments(_ view: NSView) -> [NSSegmentedControl] {
            if let picker = view as? NSSegmentedControl { return [picker] }
            return view.subviews.flatMap(segments)
        }
        for picker in segments(host) {
            let titles = (0..<picker.segmentCount).map { picker.label(forSegment: $0) }
            guard let index = titles.firstIndex(of: label), marker == nil || titles.contains(marker) else { continue }
            picker.selectedSegment = index
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            settle(host)
            return
        }
        XCTFail("Missing segmented option \(label)")
    }

    @MainActor private func hidden(_ host: NSView, dark: Bool, height: CGFloat = 620) -> NSWindow {
        let frame = NSRect(x: 0, y: 0, width: 440, height: height)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = frame
        XCTAssertFalse(window.isVisible)
        return window
    }

    @MainActor private func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.frame.width, 440, accuracy: 0.5)
    }

    @MainActor private func find(_ text: String, in node: NSObject) -> AnyObject? {
        for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
            where node.responds(to: NSSelectorFromString(key)) {
            if let string = node.value(forKey: key) as? String, string.contains(text) { return node }
        }
        guard node.responds(to: NSSelectorFromString("accessibilityChildren")) else { return nil }
        for child in node.value(forKey: "accessibilityChildren") as? [NSObject] ?? [] {
            if let result = find(text, in: child) { return result }
        }
        return nil
    }

    @MainActor private func capture(_ host: NSView, name: String, dark: Bool) throws {
        guard let path = ProcessInfo.processInfo.environment["TOKENBAR_DASHBOARD_PREVIEW_DIR"], !path.isEmpty else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent(name + (dark ? "-dark.png" : ".png")), options: .atomic)
    }
}
