import Foundation
import XCTest
@testable import TokenBar

final class NoticeRegressionTests: XCTestCase {
    func testEverySupportedWindowCanReportLowBalanceAndNewCycle() throws {
        var state = QuotaInsightState()
        let ranges = (1...64).map { i in
            QuotaWindow(id: "w\(i)", label: "窗口 \(i)", remainingPercent: i == 17 || i == 64 ? 9 : 80,
                        resetsAt: now.addingTimeInterval(i == 17 || i == 64 ? 60 : 3600))
        }
        var current = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: ranges)
        state.update(accounts: [account], readings: [account.id: current], preferences: preferences, now: now)
        XCTAssertEqual(state.events.compactMap(\.windowID), ["w17", "w64"])
        let time = now.addingTimeInterval(61)
        current.lastSuccessAt = time
        for i in [16, 63] {
            current.windows[i].resetsAt = time.addingTimeInterval(600)
            current.windows[i].remainingPercent = 100
        }
        state.update(accounts: [account], readings: [account.id: current], preferences: preferences, now: time)
        XCTAssertEqual(state.events.filter { $0.kind == .reset }.compactMap(\.windowID), ["w17", "w64"])
        XCTAssertEqual(state.previous.count, 65)
        try state.validate()
    }

    func testSaturatedCatalogDoesNotCycleUnchangedWarningsThroughTheInbox() throws {
        let many = (0..<140).map { index in
            AccountConfig(provider: .snapshot, name: "Slot \(index)", method: .snapshotFile, location: "/fixture")
        }
        let windows = (1...16).map { QuotaWindow(id: "w\($0)", label: "窗口", remainingPercent: 0) }
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: windows)
        let inputs = Dictionary(uniqueKeysWithValues: many.map { ($0.id, reading) })
        var state = QuotaInsightState()
        state.update(accounts: many, readings: inputs, preferences: preferences, now: now)
        try state.validate()
        let original = state.events.map(\.id)
        XCTAssertEqual(original.count, 100)
        state.update(accounts: many, readings: inputs, preferences: preferences, now: now.addingTimeInterval(10))
        XCTAssertTrue(state.events.map(\.id) == original, "Unchanged observations must not replace the inbox again at capacity")
        try state.validate()
    }

    private let account = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: "/fixture.json")
    private let preferences = QuotaInsightPreferences()
    private let now = Date(timeIntervalSince1970: 1_793_145_600)

    private func reading(at date: Date, remaining: Double, reset: Date) -> AccountReading {
        AccountReading(status: .connected, checkedAt: date, lastSuccessAt: date,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: remaining, resetsAt: reset)])
    }

    func testNewCycleWaitsForTheSourceToCrossThePreviousDeadline() {
        var state = QuotaInsightState()
        let deadline = now.addingTimeInterval(30)
        let previous = reading(at: now, remaining: 70, reset: deadline)
        state.update(accounts: [account], readings: [account.id: previous], preferences: preferences, now: now)
        let next = deadline.addingTimeInterval(10)
        var current = reading(at: next, remaining: 5, reset: next.addingTimeInterval(3600))
        current.sourceCollectedAt = deadline.addingTimeInterval(-1)
        XCTAssertTrue(current.isFresh(at: next))
        state.update(accounts: [account], readings: [account.id: current], preferences: preferences, now: next)
        XCTAssertTrue(state.events.isEmpty, "A newly checked pre-reset sample cannot confirm the new cycle or its balance")
        current.sourceCollectedAt = deadline
        for offset in [1.0, 2] {
            state.update(accounts: [account], readings: [account.id: current], preferences: preferences, now: next.addingTimeInterval(offset))
        }
        XCTAssertEqual(state.events.map(\.kind), [.reset, .low])
        XCTAssertEqual(state.events.map(\.createdAt), [Date](repeating: next.addingTimeInterval(1), count: 2))
    }

    func testQueuedNoticesRequireAWindowThatStillSupportsTheEvent() {
        var state = QuotaInsightState()
        let initial = reading(at: now, remaining: 50, reset: now.addingTimeInterval(10))
        state.update(accounts: [account], readings: [account.id: initial], preferences: preferences, now: now)
        let next = now.addingTimeInterval(20)
        let current = reading(at: next, remaining: 5, reset: next.addingTimeInterval(3600))
        state.update(accounts: [account], readings: [account.id: current], preferences: preferences, now: next)
        XCTAssertEqual(state.events.map(\.kind), [.reset, .low])
        func actionable(_ reading: AccountReading) -> [QuotaInsightEvent.Kind] {
            state.events.filter {
                state.isActionable($0, account: account, reading: reading, preferences: preferences, now: next)
            }.map(\.kind)
        }
        XCTAssertEqual(actionable(current), [.reset, .low])
        var changed = current
        changed.windows[0].unlimited = true
        XCTAssertTrue(actionable(changed).isEmpty)
        changed = current
        changed.windows[0].unit = "requests"
        XCTAssertTrue(actionable(changed).isEmpty)
        changed = current
        changed.windows[0].remainingPercent = nil
        XCTAssertTrue(actionable(changed).isEmpty)
    }

    func testLargeCatalogReservesLoginObservationsBeforeFillingWindowCapacity() throws {
        var accounts = (0..<125).map { index in
            AccountConfig(provider: .snapshot, name: "Account \(index)", method: .snapshotFile, location: "/fixture-\(index).json")
        }
        let windows = (0..<16).map { index in
            QuotaWindow(id: "window-\(index)", label: "窗口", remainingPercent: 60)
        }
        let value = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: windows)
        var inputs = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, value) })
        let last = try XCTUnwrap(accounts.last)
        inputs[last.id]?.status = .needsAuth
        var state = QuotaInsightState()
        for offset in [0.0, 10] {
            state.update(accounts: accounts, readings: inputs, preferences: preferences, now: now.addingTimeInterval(offset))
            XCTAssertEqual(state.previous.count, 2048)
            XCTAssertTrue(accounts.allSatisfy { state.previous[$0.id.uuidString + "/auth"] != nil })
            XCTAssertEqual(state.events.map(\.kind), [.authentication])
            try state.validate()
        }
        for index in accounts.indices { accounts[index].enabled = false }
        let added = AccountConfig(provider: .snapshot, name: "Added", method: .snapshotFile, location: "/added.json")
        state.update(accounts: accounts + [added], readings: [added.id: value], preferences: preferences, now: now.addingTimeInterval(20))
        XCTAssertNotNil(state.previous[added.id.uuidString + "/auth"])
        try state.validate()
    }

    @MainActor
    func testUnchangedInsightsRetryAfterStorageRecovers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let profile = root.appendingPathComponent("profile")
        let backup = root.appendingPathComponent("saved")
        let suite = "NoticeRegression.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AppStore(directory: profile, startTimers: false, defaults: defaults)
        defer { store.stop() }
        try store.storePersistence.save([account], name: "accounts.json")
        store.now = now
        store.accounts = [account]
        store.readings = [account.id: reading(at: now, remaining: 5, reset: now.addingTimeInterval(3600))]
        store.insightsPrimed = true
        try FileManager.default.moveItem(at: profile, to: backup)
        try Data().write(to: profile)
        store.storeInsights.updateInsights()
        XCTAssertTrue(store.issues.contains { $0.key == .insightsWriteFailed })
        let expected = store.insightState
        try FileManager.default.removeItem(at: profile)
        try FileManager.default.moveItem(at: backup, to: profile)
        store.storeInsights.updateInsights()
        XCTAssertFalse(store.issues.contains { $0.key == .insightsWriteFailed })
        let saved = try Data(contentsOf: profile.appendingPathComponent("quota-insights.json"))
        XCTAssertEqual(try JSONDecoder().decode(QuotaInsightState.self, from: saved), expected)
    }

    @MainActor
    func testRefreshDoesNotPruneHistoryUntilAccountListIsKnown() async throws {
        let observed = Date().addingTimeInterval(-5)
        var history = QuotaInsightState()
        let sample = reading(at: observed, remaining: 5, reset: observed.addingTimeInterval(3600))
        history.update(accounts: [account], readings: [account.id: sample], preferences: preferences, now: observed)
        let saved = try JSONEncoder().encode(history)
        var inactive = account
        inactive.id = UUID()
        inactive.enabled = false
        let partial = try JSONEncoder().encode([inactive, nil] as [AccountConfig?])
        for input in [nil, Data("corrupt".utf8), partial] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let suite = "NoticeRegression.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("quota-insights.json")
            try saved.write(to: file)
            try input?.write(to: root.appendingPathComponent("accounts.json"))
            let store = AppStore(directory: root, startTimers: false, defaults: defaults)
            defer { store.stop() }
            XCTAssertEqual(store.accountsReadFailed, input != nil)
            await store.refreshScheduler.refresh()
            XCTAssertEqual(try Data(contentsOf: file), saved)
            XCTAssertTrue(store.storeInsights.visibleInsightEvents.isEmpty)
            if input == nil {
                try store.storePersistence.save([AccountConfig](), name: "accounts.json")
                await store.refreshScheduler.refresh()
                XCTAssertTrue(try JSONDecoder().decode(QuotaInsightState.self, from: Data(contentsOf: file)).events.isEmpty)
            }
        }
    }
}
