import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class AccountEnablementTests: XCTestCase {
    @MainActor
    func testDisabledStandaloneAccountsNeverReadCredentialsFetchOrRefreshTokens() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let io = EnablementIO()
        let store = fixture.store(io: io, rejectsReads: true)
        defer { store.stop() }
        store.accounts = [
            AccountConfig(provider: .codex, name: "Disabled Codex", method: .keychain, location: "synthetic-codex", enabled: false),
            AccountConfig(provider: .claude, name: "Disabled Claude", method: .keychain, location: "synthetic-claude", enabled: false),
            AccountConfig(provider: .grok, name: "Disabled Grok", method: .keychain, location: "synthetic-grok", enabled: false),
            AccountConfig(provider: .snapshot, name: "Disabled JSON", method: .snapshotURL,
                          location: "https://fixture.example.test/disabled", enabled: false)
        ]
        await store.refreshScheduler.refresh()
        await store.refreshScheduler.refresh(historyOnly: true)
        XCTAssertEqual(io.httpReads, 0)
        XCTAssertEqual(io.credentialReads, 0)
        XCTAssertEqual(io.sshReads, 0)
        XCTAssertTrue(store.readings.isEmpty)
    }

    @MainActor
    func testDisabledAccountIsHiddenFromDashboardMenuWidgetCalendarInboxAndNoticeDelivery() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let io = EnablementIO(data: try fixture.document([fixture.row("one", percent: 5)]))
        let store = fixture.store(io: io)
        defer { store.stop() }
        var account = fixture.source
        account.sourceAccountID = "one"
        try await store.accountRegistry.connect(account)
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == account.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        store.insightsPrimed = true
        store.storeInsights.updateInsights()
        XCTAssertFalse(store.visibleDashboardAccounts.isEmpty)
        XCTAssertFalse(store.menuBarPresenter.selectedMenuMetrics.isEmpty)
        XCTAssertEqual(store.widgetSnapshot()?.accounts.map(\.id), [account.id])
        XCTAssertFalse(store.calendarModel().events.isEmpty)
        XCTAssertFalse(store.storeInsights.visibleInsightEvents.isEmpty)
        var preferences = store.noticePreferences
        preferences.enabled = true; preferences.lowBalance = true
        preferences.quietStart = 0; preferences.quietEnd = 0
        store.storeInsights.updateNoticePreferences(preferences)
        store.accountRegistry.setAccountEnabled(account, enabled: false)
        XCTAssertTrue(store.visibleDashboardAccounts.isEmpty)
        XCTAssertTrue(store.menuBarPresenter.selectedMenuMetrics.isEmpty)
        XCTAssertTrue(store.menuBarPresenter.availableMenuMetrics.isEmpty)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().toolTip, "未选择菜单栏额度")
        XCTAssertTrue(try XCTUnwrap(store.widgetSnapshot()).accounts.isEmpty)
        XCTAssertTrue(store.calendarModel().events.isEmpty)
        XCTAssertTrue(store.storeInsights.visibleInsightEvents.isEmpty)
        XCTAssertEqual(store.storeInsights.unreadInsightCount, 0)
        XCTAssertNil(store.storeInsights.takeNextNotice())
        XCTAssertNotNil(store.readings[account.id])
    }

    @MainActor
    func testDisabledRefreshRetainsInsightHistoryAndReenableRestoresInboxImmediately() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let io = EnablementIO()
        let store = fixture.store(io: io, rejectsReads: true)
        defer { store.stop() }
        let account = fixture.source, now = Date()
        store.now = now
        store.accounts = [account]
        store.readings = [account.id: AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 5, resetsAt: now.addingTimeInterval(3600))])]
        store.insightsPrimed = true
        store.storeInsights.updateInsights()
        let original = store.insightState
        XCTAssertEqual(original.events.count, 1)
        var notices = store.noticePreferences
        notices.enabled = true; notices.lowBalance = true; notices.quietStart = 0; notices.quietEnd = 0
        store.storeInsights.updateNoticePreferences(notices)
        store.accountRegistry.setAccountEnabled(account, enabled: false)
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.insightState.events, original.events)
        XCTAssertEqual(store.insightState.previous, original.previous)
        XCTAssertEqual(store.insightState.identities, original.identities)
        XCTAssertEqual(store.insightState.sourceIdentities, original.sourceIdentities)
        XCTAssertEqual(store.insightState.seen, original.seen)
        XCTAssertTrue(store.storeInsights.visibleInsightEvents.isEmpty)
        XCTAssertEqual(store.storeInsights.unreadInsightCount, 0)
        XCTAssertNil(store.storeInsights.takeNextNotice())
        XCTAssertEqual(io.httpReads, 0)
        store.accountRegistry.setAccountEnabled(account, enabled: true)
        XCTAssertEqual(store.storeInsights.visibleInsightEvents, original.events)
        XCTAssertEqual(store.storeInsights.unreadInsightCount, 1)
        XCTAssertEqual(io.httpReads, 0, "The retained inbox returns before the re-enable refresh starts.")
        store.storeInsights.updateInsights()
        XCTAssertEqual(store.insightState.events, original.events, "Re-enabling must not generate the same low-balance event again.")
    }

    @MainActor
    func testDisableAndRestartPreserveReadingHistoryAndMenuSelectionForImmediateReenable() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let io = EnablementIO(data: try fixture.document([fixture.row("one", percent: 73)]))
        let store = fixture.store(io: io)
        defer { store.stop() }
        var account = fixture.source
        account.sourceAccountID = "one"
        try await store.accountRegistry.connect(account)
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == account.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        let past = QuotaResetRecord(id: "weekly", label: "每周", group: "default", resetsAt: Date().addingTimeInterval(-60))
        store.resetCalendarHistory.mergeSynced([past], account: account, reading: store.readings[account.id], at: Date())
        store.storePersistence.persistResetCalendarHistoryIfNeeded()
        let selection = store.menuQuotaSelection
        let reading = try XCTUnwrap(store.readings[account.id])
        let history = store.resetCalendarHistory
        store.accountRegistry.setAccountEnabled(account, enabled: false)
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.readings[account.id], reading)
        XCTAssertEqual(store.resetCalendarHistory, history)
        XCTAssertEqual(store.menuQuotaSelection, selection)

        let restored = fixture.store(io: io)
        defer { restored.stop() }
        XCTAssertEqual(restored.accountRegistry.disabledAccounts.map(\.id), [account.id])
        XCTAssertEqual(restored.readings[account.id]?.windows, reading.windows)
        XCTAssertEqual(restored.menuQuotaSelection, selection)
        XCTAssertEqual(restored.resetCalendarHistory.records(for: account, reading: restored.readings[account.id]),
                       store.resetCalendarHistory.records(for: account, reading: store.readings[account.id]))
        let readsBeforeEnable = io.httpReads
        restored.accountRegistry.setAccountEnabled(account, enabled: true)
        XCTAssertEqual(restored.accountRegistry.enabledAccounts.map(\.id), [account.id])
        XCTAssertEqual(restored.menuQuotaSelection, selection)
        XCTAssertTrue(restored.menuBarPresenter.effectiveMenuSelection.contains(MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")))
        XCTAssertTrue(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle.contains("73%"))
        XCTAssertEqual(io.httpReads, readsBeforeEnable, "Cached values return before the re-enable refresh starts.")
        await restored.refreshScheduler.refresh()
        XCTAssertGreaterThan(io.httpReads, readsBeforeEnable)
        XCTAssertFalse(restored.calendarModel().events.isEmpty)
    }

    @MainActor
    func testAllDisabledSubscriptionWithDiscoveryOffDoesNotReadItsSourceEvenAfterRestart() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let io = EnablementIO(data: try fixture.document([fixture.row("one")]))
        let store = fixture.store(io: io)
        defer { store.stop() }
        try await store.accountRegistry.connectSnapshotSource(fixture.source)
        let account = try XCTUnwrap(store.accounts.first)
        store.accountRegistry.setAccountDiscovery(fixture.source.id, enabled: false)
        store.accountRegistry.setAccountEnabled(account, enabled: false)
        let old = store.readings[account.id]
        let reads = io.httpReads, credentials = io.credentialReads
        io.replaceData(Data("invalid synthetic snapshot".utf8))
        await store.refreshScheduler.refresh()
        XCTAssertNoThrow(try store.storeCloudSync.importCloudCatalog(SnapshotCatalog(entries: []), sourceID: fixture.source.id))
        XCTAssertEqual(io.httpReads, reads)
        XCTAssertEqual(io.credentialReads, credentials)
        XCTAssertEqual(store.readings[account.id], old)
        let restored = fixture.store(io: io)
        defer { restored.stop() }
        await restored.refreshScheduler.refresh()
        XCTAssertEqual(io.httpReads, reads)
        XCTAssertEqual(io.credentialReads, credentials)
        XCTAssertFalse(try XCTUnwrap(restored.accounts.first).enabled)
        XCTAssertEqual(restored.readings[account.id]?.windows, old?.windows)
    }

    @MainActor
    func testDiscoveryStillAddsNewAccountWithoutCollectingDisabledKnownAccount() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let io = EnablementIO(data: try fixture.document([fixture.row("one", percent: 73)]))
        let store = fixture.store(io: io)
        defer { store.stop() }
        try await store.accountRegistry.connectSnapshotSource(fixture.source)
        let disabled = try XCTUnwrap(store.accounts.first)
        store.accountRegistry.setAccountEnabled(disabled, enabled: false)
        let old = store.readings[disabled.id]
        let reads = io.httpReads
        io.replaceData(try fixture.document([fixture.row("one", percent: 1), fixture.row("two", percent: 88)]))
        await store.refreshScheduler.refresh()
        XCTAssertEqual(io.httpReads, reads + 1)
        XCTAssertEqual(store.accounts.count, 2)
        XCTAssertFalse(try XCTUnwrap(store.accounts.first { $0.id == disabled.id }).enabled)
        XCTAssertEqual(store.readings[disabled.id], old)
        let added = try XCTUnwrap(store.accounts.first { $0.sourceAccountID == "two" })
        XCTAssertTrue(added.enabled)
        XCTAssertEqual(store.readings[added.id]?.windows.first?.remainingPercent, 88)
        XCTAssertEqual(store.visibleDashboardAccounts.map(\.id), [added.id])
    }

    @MainActor
    func testCloudDisableDuringSourceReadRejectsItsLateReadingAndKeepsCacheAcrossRestart() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let io = EnablementIO(data: try fixture.document([fixture.row("one", percent: 73)]))
        let seed = fixture.store(io: io)
        try await seed.accountRegistry.connectSnapshotSource(fixture.source)
        seed.accountRegistry.setAccountDiscovery(fixture.source.id, enabled: false)
        let account = try XCTUnwrap(seed.accounts.first)
        seed.stop()
        let gate = EnablementReadGate(data: try fixture.document([fixture.row("one", percent: 1)]))
        let client = ProviderClient(credentialReader: { _, _ in throw ProviderError.needsAuth },
                                    credentialKeychain: EnablementNoKeychain(),
                                    httpReader: { _ in await gate.read() },
                                    sshReader: { _ in XCTFail("No SSH expected."); throw ProviderError.unavailable })
        let store = AppStore(directory: fixture.state, client: client, startTimers: false,
                             defaults: UserDefaults(suiteName: fixture.suite)!)
        defer { store.stop() }
        let old = try XCTUnwrap(store.readings[account.id])
        let refresh = Task { await store.refreshScheduler.refresh() }
        await gate.waitUntilStarted()
        let key = store.storeCloudSync.cloudKey(account)
        try store.storeCloudSync.applyCloudRecords([
            "a:" + key: .object(["enabled": .bool(false)]),
            "s:enabledAccounts": .object(["value": .object([key: .bool(true)])])
        ], switches: true)
        await gate.release()
        await refresh.value
        XCTAssertFalse(try XCTUnwrap(store.accounts.first).enabled)
        XCTAssertEqual(store.readings[account.id], old, "A response started before the cloud disable cannot replace the retained reading.")
        XCTAssertTrue(store.menuBarPresenter.selectedMenuMetrics.isEmpty)
        XCTAssertTrue(store.visibleDashboardAccounts.isEmpty)
        let restored = fixture.store(io: io)
        defer { restored.stop() }
        XCTAssertFalse(try XCTUnwrap(restored.accounts.first).enabled)
        XCTAssertEqual(restored.readings[account.id]?.windows.first?.remainingPercent, 73)
    }

    @MainActor
    func testCloudAccountEnabledFieldAndLegacyAggregateSwitchRemainReadableAndPersisted() async throws {
        let fixture = try EnablementFixture()
        defer { fixture.remove() }
        let store = fixture.store(io: EnablementIO(), rejectsReads: true)
        defer { store.stop() }
        var account = fixture.source
        account.sourceAccountID = "one"
        store.accounts = [account]
        try store.storePersistence.save(store.accounts, name: "accounts.json")
        let key = store.storeCloudSync.cloudKey(account)
        try store.storeCloudSync.applyCloudRecords([
            "a:" + key: .object(["enabled": .bool(false)]),
            "s:enabledAccounts": .object(["value": .object([key: .bool(true)])])
        ], switches: true)
        XCTAssertFalse(try XCTUnwrap(store.accounts.first).enabled, "The per-account choice overrides a conflicting legacy aggregate.")
        let exported = try store.storeCloudSync.exportCloudRecords()
        XCTAssertEqual(exported["a:" + key]?["enabled"], .bool(false))
        let readOnly = ["a:" + key: SyncJSON.object(["enabled": .bool(true), "source": .string("god")])]
        let kept = store.storeCloudSync.preservingAccountSwitches(in: readOnly, syncSwitches: true)
        XCTAssertEqual(kept["a:" + key]?["enabled"], .bool(false))
        XCTAssertEqual(kept["a:" + key]?["source"], .string("god"))
        XCTAssertNil(store.storeCloudSync.preservingAccountSwitches(in: readOnly, syncSwitches: false)["a:" + key]?["enabled"])
        XCTAssertEqual(exported["s:enabledAccounts"]?["value"]?[key], .bool(false))
        let restored = fixture.store(io: EnablementIO(), rejectsReads: true)
        defer { restored.stop() }
        XCTAssertFalse(try XCTUnwrap(restored.accounts.first).enabled)
        try restored.storeCloudSync.applyCloudRecords(["a:" + key: .object(["kind": .string("account")])], switches: true)
        XCTAssertFalse(try XCTUnwrap(restored.accounts.first).enabled, "A record without the additive field keeps the stored choice.")
        try restored.storeCloudSync.applyCloudRecords(["s:enabledAccounts": .object(["value": .object([key: .bool(true)])])], switches: true)
        XCTAssertTrue(try XCTUnwrap(restored.accounts.first).enabled)
        try restored.storeCloudSync.applyCloudRecords(["a:" + key: .object(["enabled": .bool(false)])], switches: false)
        XCTAssertTrue(try XCTUnwrap(restored.accounts.first).enabled, "Switch sync remains opt-in.")
        XCTAssertTrue(try XCTUnwrap(fixture.store(io: EnablementIO(), rejectsReads: true).accounts.first).enabled)
    }
}

private final class EnablementFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-Enablement-" + UUID().uuidString)
    let suite = "TokenBar.Enablement." + UUID().uuidString
    let source = AccountConfig(provider: .snapshot, name: "Synthetic source", method: .snapshotURL,
                               location: "https://fixture.example.test/enablement")
    var state: URL { root.appendingPathComponent("state") }
    init() throws { try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true) }
    @MainActor
    func store(io: EnablementIO, rejectsReads: Bool = false) -> AppStore {
        let client = ProviderClient(credentialReader: { _, _ in
            io.readCredential()
            if rejectsReads { XCTFail("Disabled accounts must not read credentials.") }
            throw ProviderError.needsAuth
        }, credentialKeychain: EnablementNoKeychain(), httpReader: { _ in
            if rejectsReads { XCTFail("Disabled accounts must not fetch quotas or refresh tokens.") }
            return io.readHTTP()
        }, sshReader: { _ in
            io.readSSH(); XCTFail("Enablement tests must not start SSH.")
            throw ProviderError.unavailable
        })
        return AppStore(directory: state, client: client, startTimers: false, defaults: UserDefaults(suiteName: suite)!)
    }
    func row(_ id: String, percent: Double = 70) -> [String: Any] {
        let now = Date()
        return ["id": id, "serviceLabel": "Codex", "product": "codex", "status": "connected",
                "profile": ["email": id + "@example.test"], "lastSuccessAt": now.timeIntervalSince1970,
                "windows": [["id": "weekly", "label": "每周", "remainingPercent": percent,
                             "startsAt": now.addingTimeInterval(-86_400).timeIntervalSince1970,
                             "resetsAt": now.addingTimeInterval(3_600).timeIntervalSince1970]]]
    }
    func document(_ rows: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "collectedAt": Date().timeIntervalSince1970, "accounts": rows])
    }
    func remove() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private final class EnablementIO: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data
    private var http = 0, credentials = 0, ssh = 0
    init(data: Data = Data()) { self.data = data }
    var httpReads: Int { lock.lock(); defer { lock.unlock() }; return http }
    var credentialReads: Int { lock.lock(); defer { lock.unlock() }; return credentials }
    var sshReads: Int { lock.lock(); defer { lock.unlock() }; return ssh }
    func replaceData(_ data: Data) { lock.lock(); defer { lock.unlock() }; self.data = data }
    func readHTTP() -> Data { lock.lock(); defer { lock.unlock() }; http += 1; return data }
    func readCredential() { lock.lock(); defer { lock.unlock() }; credentials += 1 }
    func readSSH() { lock.lock(); defer { lock.unlock() }; ssh += 1 }
}

private struct EnablementNoKeychain: CredentialKeychain {
    func read(service: String, account: String?) throws -> Data {
        XCTFail("Enablement tests must not access Keychain."); throw ProviderError.needsAuth
    }
    func update(_ data: Data, replacing original: Data, service: String, account: String?) throws {
        XCTFail("Enablement tests must not update Keychain."); throw ProviderError.awaitingClientRefresh
    }
    // Startup recovery may enumerate; an empty recovery store is the expected state.
    func readRecovery(account: String) throws -> Data? { nil }
    func saveRecovery(_ data: Data, account: String) throws {
        XCTFail("Enablement tests must not write OAuth recovery records.")
    }
    func deleteRecovery(account: String) throws {}
    func recoveryRecords() throws -> [String: Data] { [:] }
}

private actor EnablementReadGate {
    let data: Data
    private var started = false
    private var released = false
    private var starts: [CheckedContinuation<Void, Never>] = []
    private var reads: [CheckedContinuation<Data, Never>] = []
    init(data: Data) { self.data = data }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { starts.append($0) }
    }
    func read() async -> Data {
        started = true
        starts.forEach { $0.resume() }; starts = []
        if released { return data }
        return await withCheckedContinuation { reads.append($0) }
    }
    func release() {
        released = true
        reads.forEach { $0.resume(returning: data) }; reads = []
    }
}
