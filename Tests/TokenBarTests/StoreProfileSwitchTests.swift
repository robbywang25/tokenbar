import Foundation
import XCTest
@testable import TokenBar

final class StoreProfileSwitchTests: XCTestCase {
    @MainActor
    func testExporterHoldsFocusAcrossProfileSwitchUntilItsOwnDismissal() async throws {
        let fixture = try ProfileFixture(); defer { fixture.remove() }
        let store = AppStore(directory: fixture.local, client: fixture.client, startTimers: false, defaults: fixture.localDefaults)
        defer { store.stop() }
        let generation = store.profileGeneration
        let localExport = try XCTUnwrap(store.beginFileExport(generation: generation))
        await store.switchProfile(to: fixture.godProfile)
        XCTAssertTrue(store.isPresentingFileExporter, "Switching profiles does not dismiss the native save panel synchronously")
        XCTAssertFalse(PopoverPolicy(signingInWithCode: false, fileExporterPresented: store.isPresentingFileExporter).dismissesOnFocusLoss)
        XCTAssertNil(store.beginFileExport(generation: generation), "An old view cannot start an export in the new profile")
        let godExport = try XCTUnwrap(store.beginFileExport(generation: store.profileGeneration))
        XCTAssertFalse(store.finishFileExport(localExport), "An old completion cannot update the current profile's UI")
        XCTAssertTrue(store.isPresentingFileExporter, "The old callback must not release a newer panel's focus hold")
        XCTAssertFalse(store.finishFileExport(localExport), "Duplicate disappearance/completion callbacks are harmless")
        XCTAssertTrue(store.isPresentingFileExporter)
        XCTAssertTrue(store.finishFileExport(godExport))
        XCTAssertFalse(store.isPresentingFileExporter)
    }

    @MainActor
    func testExporterCancellationAfterProfileRoundTripReleasesOnlyItsPresentation() async throws {
        let fixture = try ProfileFixture(); defer { fixture.remove() }
        let store = AppStore(directory: fixture.local, client: fixture.client, startTimers: false, defaults: fixture.localDefaults)
        defer { store.stop() }
        let export = try XCTUnwrap(store.beginFileExport(generation: store.profileGeneration))
        await store.switchProfile(to: fixture.godProfile)
        await store.switchProfile(to: fixture.localProfile)
        XCTAssertTrue(store.isPresentingFileExporter)
        XCTAssertFalse(store.finishFileExport(export), "Returning to the same directory does not revive the old generation")
        XCTAssertFalse(store.isPresentingFileExporter)
        XCTAssertTrue(PopoverPolicy(signingInWithCode: false, fileExporterPresented: store.isPresentingFileExporter).dismissesOnFocusLoss)
    }

    @MainActor
    func testProfileRoundTripRestoresAccountsReadingsAndPreferences() async throws {
        let fixture = try ProfileFixture(); defer { fixture.remove() }
        let store = AppStore(directory: fixture.local, client: fixture.client, startTimers: false, defaults: fixture.localDefaults)
        defer { store.stop() }
        let account = AccountConfig(provider: .snapshot, name: "Synthetic local", method: .snapshotFile,
            location: fixture.local.appendingPathComponent("source.json").path)
        let reading = AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: Date(),
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 42)])
        store.accounts = [account]
        try store.storePersistence.save(store.accounts, name: "accounts.json")
        store.setReading(reading, for: account)
        store.menuBarPresenter.rememberMenuReadings()
        store.menuBarPresenter.setShowsAgentPrefix(false)
        store.setCalendarTimeZone("UTC")
        store.setCalendarCodingOnly(true)
        store.updateRefreshInterval(30)
        var notices = store.noticePreferences; notices.lowBalance = true; notices.useBeforeReset = false
        store.storeInsights.updateNoticePreferences(notices)
        let selection = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")
        store.menuQuotaSelection = [selection]; store.menuBarPresenter.rememberMenuChoices()
        // The profile boundary also flushes readings which have not been persisted yet.
        var published = 0
        store.onWidgetSnapshotChange = { _ in published += 1 }
        await store.switchProfile(to: fixture.godProfile)
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.readings.isEmpty)
        XCTAssertTrue(store.showsAgentPrefix)
        XCTAssertEqual(store.calendarTimeZoneID, "local")
        XCTAssertFalse(store.calendarCodingOnly)
        XCTAssertEqual(store.refreshSeconds, 10)
        XCTAssertNotEqual(store.noticePreferences, notices)
        XCTAssertNil(store.menuQuotaSelection)
        store.updateRefreshInterval(60)
        var godAccount = AccountConfig(provider: .snapshot, name: "Synthetic God", method: .snapshotFile,
            location: fixture.god.appendingPathComponent("independent.json").path)
        godAccount.enabled = false
        store.accounts = [godAccount]
        try store.storePersistence.save(store.accounts, name: "accounts.json")
        var godNotices = store.noticePreferences; godNotices.enabled = false
        store.storeInsights.updateNoticePreferences(godNotices)
        await store.switchProfile(to: fixture.localProfile)
        XCTAssertEqual(store.accounts, [account])
        XCTAssertEqual(store.readings[account.id], reading)
        XCTAssertFalse(store.showsAgentPrefix)
        XCTAssertEqual(store.calendarTimeZoneID, "UTC")
        XCTAssertTrue(store.calendarCodingOnly)
        XCTAssertEqual(store.refreshSeconds, 30)
        XCTAssertEqual(store.noticePreferences, notices)
        XCTAssertEqual(store.menuQuotaSelection, [selection])
        XCTAssertEqual(store.refreshScheduler.activeTimerCount, 0)
        XCTAssertEqual(published, 2, "Only the fully loaded profile is published")
        await store.switchProfile(to: fixture.godProfile)
        XCTAssertEqual(store.refreshSeconds, 60)
        XCTAssertEqual(store.accounts, [godAccount])
        XCTAssertFalse(store.accounts[0].enabled)
        XCTAssertEqual(store.noticePreferences, godNotices)
    }

    @MainActor
    func testSwitchReplacesTimersAndStopLeavesNone() async throws {
        let fixture = try ProfileFixture(); defer { fixture.remove() }
        let store = AppStore(directory: fixture.local, client: fixture.client, startTimers: true, defaults: fixture.localDefaults)
        defer { store.stop() }
        XCTAssertEqual(store.refreshScheduler.activeTimerCount, 2)
        await store.switchProfile(to: fixture.godProfile)
        XCTAssertEqual(store.refreshScheduler.activeTimerCount, 2)
        await store.switchProfile(to: fixture.localProfile)
        XCTAssertEqual(store.refreshScheduler.activeTimerCount, 2)
        store.stop()
        XCTAssertEqual(store.refreshScheduler.activeTimerCount, 0)
    }

    @MainActor
    func testLateConnectionCannotAttachToNextProfileOrClearItsConnection() async throws {
        let fixture = try ProfileFixture(); defer { fixture.remove() }
        let localStarted = expectation(description: "local connection suspended")
        let godStarted = expectation(description: "God connection suspended")
        let localGate = ProfileResponseGate(), godGate = ProfileResponseGate()
        let client = ProviderClient(credentialReader: { _, _ in throw ProviderError.needsAuth }, credentialKeychain: OAuthFakeKeychain(),
            httpReader: { request in
                if request.url?.path == "/local" { return await localGate.wait(started: localStarted) }
                return await godGate.wait(started: godStarted)
            }, sshReader: { _ in throw ProviderError.unavailable })
        let store = AppStore(directory: fixture.local, client: client, startTimers: false, defaults: fixture.localDefaults)
        defer { store.stop() }
        let localAccount = AccountConfig(provider: .snapshot, name: "Synthetic local", method: .snapshotURL,
            location: "https://quota.example.test/local")
        let godAccount = AccountConfig(provider: .snapshot, name: "Synthetic God", method: .snapshotURL,
            location: "https://quota.example.test/god")
        let localConnection = Task { try await store.accountRegistry.connect(localAccount) }
        await fulfillment(of: [localStarted], timeout: 3)
        await store.switchProfile(to: fixture.godProfile)
        let godConnection = Task { try await store.accountRegistry.connect(godAccount) }
        await fulfillment(of: [godStarted], timeout: 3)
        await localGate.complete()
        do { try await localConnection.value; XCTFail("The old profile's connection must be abandoned") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.connecting, "The current profile still owns its in-flight connection")
        await godGate.complete()
        try await godConnection.value
        XCTAssertEqual(store.accounts, [godAccount])
        XCTAssertFalse(store.connecting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.local.appendingPathComponent("accounts.json").path))
    }

    @MainActor
    func testOldRefreshCannotFinishNewProfilesRefreshOrRunOldHooks() async throws {
        let fixture = try ProfileFixture(); defer { fixture.remove() }
        let store = AppStore(directory: fixture.local, client: fixture.client, startTimers: false, defaults: fixture.localDefaults)
        defer { store.stop() }
        let firstStarted = expectation(description: "local refresh suspended")
        let secondStarted = expectation(description: "God refresh suspended")
        var firstResume: CheckedContinuation<Void, Never>?
        var secondResume: CheckedContinuation<Void, Never>?
        var oldSaveCalls = 0
        store.onSavedStateChange = { oldSaveCalls += 1 }
        store.beforeRefresh = {
            await withCheckedContinuation { continuation in firstResume = continuation; firstStarted.fulfill() }
        }
        let first = Task { await store.refreshScheduler.refresh() }
        await fulfillment(of: [firstStarted], timeout: 3)
        await store.switchProfile(to: fixture.godProfile)
        store.beforeRefresh = {
            await withCheckedContinuation { continuation in secondResume = continuation; secondStarted.fulfill() }
        }
        let second = Task { await store.refreshScheduler.refresh() }
        await fulfillment(of: [secondStarted], timeout: 3)
        firstResume?.resume()
        await first.value
        XCTAssertTrue(store.isRefreshing, "A stale refresh must not clear the new profile's progress")
        XCTAssertNil(store.lastRefresh)
        XCTAssertEqual(oldSaveCalls, 0)
        secondResume?.resume()
        await second.value
        XCTAssertFalse(store.isRefreshing)
        XCTAssertNotNil(store.lastRefresh)
    }
}

private struct ProfileFixture {
    let root: URL
    let localDefaults: UserDefaults
    let godDefaults: UserDefaults
    private let localSuite = "TokenBarTests.Profile.Local." + UUID().uuidString
    private let godSuite = "TokenBarTests.Profile.God." + UUID().uuidString
    var local: URL { root.appendingPathComponent("local") }
    var god: URL { root.appendingPathComponent("GodProfiles/synthetic") }
    @MainActor var localProfile: StoreProfile { StoreProfile(directory: local, defaults: localDefaults) }
    @MainActor var godProfile: StoreProfile { StoreProfile(directory: god, defaults: godDefaults) }
    var client: ProviderClient {
        ProviderClient(credentialReader: { _, _ in throw ProviderError.needsAuth }, credentialKeychain: OAuthFakeKeychain(),
            httpReader: { _ in throw ProviderError.unavailable }, sshReader: { _ in throw ProviderError.unavailable })
    }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-ProfileSwitch-" + UUID().uuidString)
        localDefaults = UserDefaults(suiteName: localSuite)!
        godDefaults = UserDefaults(suiteName: godSuite)!
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func remove() {
        try? FileManager.default.removeItem(at: root)
        localDefaults.removePersistentDomain(forName: localSuite)
        godDefaults.removePersistentDomain(forName: godSuite)
    }
}

private actor ProfileResponseGate {
    private var response: CheckedContinuation<Data, Never>?
    func wait(started: XCTestExpectation) async -> Data {
        await withCheckedContinuation { continuation in response = continuation; started.fulfill() }
    }
    func complete() {
        response?.resume(returning: Data(#"{"status":"connected","windows":[{"id":"weekly","remainingPercent":42}]}"#.utf8))
        response = nil
    }
}
