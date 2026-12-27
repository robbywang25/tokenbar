import Foundation
import XCTest
@testable import TokenBar

final class MenuPresetsSyncTests: XCTestCase {
    private let legacy: [String: SyncJSON] = [
        "s:menuPresets": .object(["name": .string("menuPresets"), "kind": .string("switch"),
                                  "value": .object(["presets": .array([])])]),
        "s:menuQuotaSelection": .object(["name": .string("menuQuotaSelection"), "kind": .string("switch"),
                                         "value": .array([.object(["rawID": .string("remote-only")])])])
    ]

    @MainActor
    func testAllPresetOperationsStayOnThisDevice() throws {
        let f = try MenuPresetSyncFixture(); defer { f.remove() }
        let store = f.store("first"); defer { store.stop() }
        let account = f.account()
        store.accounts = [account]
        store.menuQuotaSelection = ["custom-selection"]
        store.menuBarPresenter.rememberMenuChoices()
        let baseline = try store.storeCloudSync.exportCloudRecords()
        var callbacks = 0
        store.onSavedStateChange = { callbacks += 1 }
        let work = try XCTUnwrap(store.activeMenuPresetID)
        store.menuPresetsController.create(name: "private-menu-sentinel")
        store.menuQuotaSelection = ["unpublished-edit"]
        store.menuBarPresenter.rememberMenuChoices()
        store.menuPresetsController.saveActive()
        let local = try XCTUnwrap(store.activeMenuPresetID)
        store.menuPresetsController.rename(id: local, name: "private-name-sentinel")
        let records = try store.storeCloudSync.exportCloudRecords()
        let bytes = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        for secret in ["private-name-sentinel", "unpublished-edit", local.uuidString, "menuPresets", "menuQuotaSelection"] {
            XCTAssertFalse(bytes.contains(secret))
        }
        store.menuPresetsController.select(id: work)
        store.menuPresetsController.delete(id: local)
        XCTAssertEqual(try store.storeCloudSync.exportCloudRecords(), baseline)
        XCTAssertEqual(callbacks, 0)
    }

    @MainActor
    func testOldValuesCannotOverwriteActivePresetOrUnsavedSelection() throws {
        let f = try MenuPresetSyncFixture(); defer { f.remove() }
        let store = f.store("first"); defer { store.stop() }
        store.menuQuotaSelection = ["before"]
        store.menuBarPresenter.rememberMenuChoices()
        let life = try XCTUnwrap(store.menuPresets.last)
        store.menuPresetsController.select(id: life.id)
        store.menuQuotaSelection = ["after"]
        store.menuBarPresenter.rememberMenuChoices()
        let before = store.menuPresetsController.state
        let file = f.root.appendingPathComponent("first/menu-presets.json")
        let bytes = try Data(contentsOf: file)
        for sync in [true, false, true] {
            try store.storeCloudSync.applyCloudRecords(legacy, switches: sync)
            XCTAssertEqual(store.menuPresetsController.state, before)
            XCTAssertEqual(store.menuQuotaSelection, ["after"])
            XCTAssertTrue(store.menuPresetsController.isModified)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), ["after"])
        }
    }

    @MainActor
    func testExplicitEmptySelectionStaysEmptyWhenReceivingTombstonesOrLegacyValues() throws {
        let f = try MenuPresetSyncFixture(); defer { f.remove() }
        let store = f.store("first"); defer { store.stop() }
        store.menuQuotaSelection = []
        store.menuBarPresenter.rememberMenuChoices()
        for incoming in [legacy, legacy.mapValues { _ in SyncJSON.null }] {
            try store.storeCloudSync.applyCloudRecords(incoming, switches: true)
            XCTAssertEqual(store.menuQuotaSelection, [])
            XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), [])
        }
    }

    @MainActor
    func testMissingAndDisabledAccountReferencesRoundTripLocally() throws {
        let f = try MenuPresetSyncFixture(); defer { f.remove() }
        let store = f.store("first"); defer { store.stop() }
        let first = f.account(enabled: false)
        store.accounts = [first]
        let window = MenuQuotaMetric.selectionID(accountID: first.id, windowID: "weekly")
        store.menuQuotaSelection = [window, first.id.uuidString + "#credits", "legacy-metric"]
        store.menuPresetsController.create(name: "工作")
        let original = try XCTUnwrap(store.activeMenuPresetID)
        store.rememberedMenuMetrics = [MenuQuotaMetric(accountID: first.id, windowID: "weekly", accountName: "Synthetic", windowLabel: "Weekly", group: "default")]
        store.accounts = []
        store.menuBarPresenter.rememberMenuChoices()
        store.menuPresetsController.load()
        XCTAssertTrue(store.menuBarPresenter.effectiveMenuSelection.contains(window))
        XCTAssertFalse(store.menuPresetsController.isModified)
        let rediscovered = f.account()
        store.accounts = [rediscovered]
        store.menuPresetsController.select(id: original)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [
            MenuQuotaMetric.selectionID(accountID: rediscovered.id, windowID: "weekly"),
            rediscovered.id.uuidString + "#credits", "legacy-metric"
        ])
        XCTAssertNil(try store.storeCloudSync.exportCloudRecords()["s:menuPresets"])
    }

    @MainActor
    func testAccountEnablementAndRemindersStillHaveTheirOwnSyncSettings() throws {
        let f = try MenuPresetSyncFixture(); defer { f.remove() }
        let store = f.store("first"); defer { store.stop() }
        let account = f.account()
        store.accounts = [account]
        store.menuQuotaSelection = ["local-choice"]
        store.menuPresetsController.create(name: "工作")
        let initial = store.menuPresetsController.state
        var incoming = legacy
        incoming["s:enabledAccounts"] = .object(["value": .object(["god:synthetic-preset-account": .bool(false)])])
        incoming["s:showsAgentPrefix"] = .object(["value": .bool(false)])
        try store.storeCloudSync.applyCloudRecords(incoming, switches: true)
        XCTAssertFalse(try XCTUnwrap(store.accounts.first).enabled)
        XCTAssertFalse(store.showsAgentPrefix)
        XCTAssertEqual(store.menuPresetsController.state, initial)
        let exported = try store.storeCloudSync.exportCloudRecords()
        XCTAssertNotNil(exported["s:menuBarNoticePreferences"])
        XCTAssertNotNil(exported["s:enabledAccounts"])
        XCTAssertNotNil(exported["s:showsAgentPrefix"])
    }

    func testLoadingOldQueueStripsBothLocalKeysFromEveryLayerWithoutLosingOtherWork() throws {
        let f = try MenuPresetSyncFixture(); defer { f.remove() }
        let file = f.root.appendingPathComponent("sync-journal.json")
        let extra: [String: SyncJSON] = ["a:local:removed": .null, "s:menuBarNoticePreferences": .object([:])]
        let all = extra.merging(legacy) { a, _ in a }
        let journal = GodSyncJournal(remote: GodSyncDocument(revision: 17, records: all), baseline: all,
                                     pending: all, initialized: true, enabledEdits: ["a:local:kept"])
        try JSONEncoder().encode(journal).write(to: file)
        let loaded = GodSyncJournalLoader.load(file)
        XCTAssertTrue(loaded.removedLocalMenuRecords)
        XCTAssertFalse(loaded.failed)
        XCTAssertEqual(loaded.journal.remote.revision, 17)
        XCTAssertEqual(loaded.journal.remote.records, extra)
        XCTAssertEqual(loaded.journal.pending, extra)
        XCTAssertEqual(loaded.journal.baseline, extra)
        XCTAssertEqual(loaded.journal.enabledEdits, ["a:local:kept"])
        try JSONEncoder().encode(loaded.journal).write(to: file)
        XCTAssertFalse(GodSyncJournalLoader.load(file).removedLocalMenuRecords)
    }

    func testLegacyMenuEditsCannotEscapeThroughCaptureRetryOrAcknowledgement() throws {
        var journal = GodSyncJournal(pending: legacy, initialized: true)
        XCTAssertTrue(journal.patch().operations.isEmpty)
        XCTAssertTrue(journal.patch(switches: false).operations.isEmpty)
        var batch = legacy
        batch["s:showsAgentPrefix"] = .object(["value": .bool(true)])
        journal.capture(batch, switches: true)
        XCTAssertEqual(journal.patch().operations.map(\.key), ["s:showsAgentPrefix"])
        let document = GodSyncDocument(revision: 2, records: batch)
        journal.rebase(document, switches: true)
        XCTAssertEqual(Set(journal.remote.records.keys), ["s:showsAgentPrefix"])
        XCTAssertEqual(Set(journal.baseline.keys), ["s:showsAgentPrefix"])
        let patch = journal.patch()
        XCTAssertTrue(journal.acknowledge(patch, document: document))
        XCTAssertTrue(journal.pending.isEmpty)
        XCTAssertEqual(Set(journal.remote.records.keys), ["s:showsAgentPrefix"])
        let payload = try JSONEncoder().encode(SyncJSON.object(["error": .string("conflict"), "state": try .encode(document)]))
        XCTAssertEqual(GodSyncDocument.conflictState(payload, newerThan: 1)?.records, journal.remote.records)
    }

    @MainActor
    func testFirstLoginSeedNeverOverridesUserChangesOrExistingDeviceState() throws {
        let f = try MenuPresetSyncFixture(); defer { f.remove() }
        let source = f.store("source"), target = f.store("target")
        defer { source.stop(); target.stop() }
        source.menuQuotaSelection = ["source"]
        source.menuBarPresenter.rememberMenuChoices()
        let seed = try XCTUnwrap(source.menuPresetsController.localLayout())
        target.menuPresetsController.reserveLocalSeed()
        target.menuQuotaSelection = ["chosen-before-import"]
        target.menuPresetsController.finishLocalSeed(seed, mapping: [:])
        XCTAssertEqual(target.menuPresetsController.active?.selection, ["chosen-before-import"])
        target.menuPresetsController.reserveLocalSeed()
        target.menuPresetsController.finishLocalSeed(seed, mapping: [:])
        XCTAssertEqual(target.menuQuotaSelection, ["chosen-before-import"])
    }
}

private final class MenuPresetSyncFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-PresetSync-" + UUID().uuidString)
    private var suites: [String] = []
    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    @MainActor
    func store(_ name: String) -> AppStore {
        let suite = "TokenBar.PresetSync." + UUID().uuidString
        suites.append(suite)
        let client = ProviderClient(credentialReader: { _, _ in XCTFail("No credentials expected."); throw ProviderError.needsAuth },
            credentialKeychain: OAuthFakeKeychain(),
            httpReader: { _ in XCTFail("No network expected."); throw ProviderError.unavailable },
            sshReader: { _ in XCTFail("No SSH expected."); throw ProviderError.unavailable })
        return AppStore(directory: root.appendingPathComponent(name), client: client, startTimers: false,
                        defaults: UserDefaults(suiteName: suite)!)
    }
    func account(enabled: Bool = true) -> AccountConfig {
        var account = AccountConfig(provider: .snapshot, name: "Synthetic preset account", method: .snapshotFile,
                                    location: root.appendingPathComponent("synthetic.json").path, enabled: enabled)
        account.cloudAccountID = "god:synthetic-preset-account"
        return account
    }
    func remove() {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try? FileManager.default.removeItem(at: root)
    }
}
