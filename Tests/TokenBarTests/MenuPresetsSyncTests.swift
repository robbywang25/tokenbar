import Foundation
import XCTest
@testable import TokenBar

final class MenuPresetsSyncTests: XCTestCase {
    @MainActor
    func testWireRoundTripRemapsAccountUUIDAndRetainsDisabledMissingMetrics() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let source = fixture.store("source"), target = fixture.store("target")
        defer { source.stop(); target.stop() }
        let original = fixture.account(enabled: false), replica = fixture.account(enabled: false)
        source.accounts = [original]; target.accounts = [replica]
        let missingWindow = MenuQuotaMetric.selectionID(accountID: original.id, windowID: "removed-window")
        source.menuQuotaSelection = [missingWindow, original.id.uuidString + "#credits"]
        source.menuPresetsController.create(name: "工作组合")
        let active = try XCTUnwrap(source.activeMenuPresetID)
        let records = try JSONDecoder().decode([String: SyncJSON].self, from: JSONEncoder().encode(source.storeCloudSync.exportCloudRecords()))
        try target.storeCloudSync.applyCloudRecords(records, switches: true)
        XCTAssertEqual(target.activeMenuPresetID, active)
        XCTAssertFalse(try XCTUnwrap(target.accounts.first).enabled)
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(try XCTUnwrap(target.menuPresetsController.active).selection, store: target),
                       [replica.id.uuidString + "#credits", MenuQuotaMetric.selectionID(accountID: replica.id, windowID: "removed-window")])
        XCTAssertEqual(target.menuBarPresenter.effectiveMenuSelection, MenuPresetsSync.resolvedSelection(try XCTUnwrap(target.menuPresetsController.active).selection, store: target))
        XCTAssertFalse(target.menuPresetsController.isModified)
        XCTAssertEqual(try target.storeCloudSync.exportCloudRecords()["s:menuPresets"], records["s:menuPresets"], "Wire metric ordering is stable across account UUIDs.")
        XCTAssertTrue(target.menuBarPresenter.selectedMenuMetrics.isEmpty, "A preset retains missing metrics without inventing displayed readings.")
    }

    @MainActor
    func testUnknownAccountReferenceSurvivesReexportAndResolvesWhenAccountAppears() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let source = fixture.store("source"), absent = fixture.store("absent"), restored = fixture.store("restored")
        defer { source.stop(); absent.stop(); restored.stop() }
        let original = fixture.account(), replica = fixture.account()
        source.accounts = [original]
        source.menuQuotaSelection = [MenuQuotaMetric.selectionID(accountID: original.id, windowID: "weekly")]
        source.menuPresetsController.create(name: "生活组合")
        try absent.storeCloudSync.applyCloudRecords(try source.storeCloudSync.exportCloudRecords(), switches: true)
        let retained = try XCTUnwrap(absent.menuPresetsController.active).selection
        XCTAssertEqual(retained.count, 1)
        XCTAssertTrue(retained[0].hasPrefix("cloud-metric:"))
        XCTAssertFalse(absent.menuPresetsController.isModified)
        restored.accounts = [replica]
        try restored.storeCloudSync.applyCloudRecords(try absent.storeCloudSync.exportCloudRecords(), switches: true)
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(try XCTUnwrap(restored.menuPresetsController.active).selection, store: restored), [MenuQuotaMetric.selectionID(accountID: replica.id, windowID: "weekly")])
        absent.accounts = [replica]
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(retained, store: absent),
                       [MenuQuotaMetric.selectionID(accountID: replica.id, windowID: "weekly")])
    }

    @MainActor
    func testSyncRetainsModifiedSelectionAndExplicitEmptyPresetList() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let source = fixture.store("source"), target = fixture.store("target")
        defer { source.stop(); target.stop() }
        let account = fixture.account(), replica = fixture.account()
        source.accounts = [account]; target.accounts = [replica]
        source.menuQuotaSelection = [MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")]
        source.menuPresetsController.create(name: "待保存组合")
        source.menuQuotaSelection = []
        try target.storeCloudSync.applyCloudRecords(try source.storeCloudSync.exportCloudRecords(), switches: true)
        XCTAssertEqual(target.menuBarPresenter.effectiveMenuSelection, [])
        XCTAssertTrue(target.menuPresetsController.isModified)
        for preset in source.menuPresets { source.menuPresetsController.delete(id: preset.id) }
        try target.storeCloudSync.applyCloudRecords(try source.storeCloudSync.exportCloudRecords(), switches: true)
        XCTAssertTrue(target.menuPresets.isEmpty)
        XCTAssertNil(target.activeMenuPresetID)
        XCTAssertEqual(target.menuBarPresenter.effectiveMenuSelection, [])
    }

    @MainActor
    func testSwitchSyncOffAndOlderDocumentsLeaveLocalPresetsUntouched() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let source = fixture.store("source"), target = fixture.store("target")
        defer { source.stop(); target.stop() }
        source.menuPresetsController.create(name: "云组合")
        let before = target.menuPresets, active = target.activeMenuPresetID
        let records = try source.storeCloudSync.exportCloudRecords()
        try target.storeCloudSync.applyCloudRecords(records, switches: false)
        XCTAssertEqual(target.menuPresets, before)
        XCTAssertEqual(target.activeMenuPresetID, active)
        var old = records; old.removeValue(forKey: "s:menuPresets")
        try target.storeCloudSync.applyCloudRecords(old, switches: true)
        XCTAssertEqual(target.menuPresets, before)
        XCTAssertEqual(target.activeMenuPresetID, active)
        var journal = GodSyncJournal()
        journal.capture(records, switches: false)
        XCTAssertFalse(journal.patch(switches: false).operations.contains { $0.key == "s:menuPresets" })
    }

    @MainActor
    func testLegacySelectionChangeWinsWhenPresetRecordIsUnchanged() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let source = fixture.store("source"), target = fixture.store("target")
        defer { source.stop(); target.stop() }
        let account = fixture.account(), replica = fixture.account()
        source.accounts = [account]; target.accounts = [replica]
        source.menuQuotaSelection = [MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")]
        source.menuPresetsController.create(name: "保存组合")
        var records = try source.storeCloudSync.exportCloudRecords()
        let savedPresets = records["s:menuPresets"]
        source.menuQuotaSelection = []
        XCTAssertEqual(try source.storeCloudSync.exportCloudRecords()["s:menuPresets"], savedPresets,
                       "Pinning only edits the existing menu selection record.")
        records["s:menuQuotaSelection"] = .object(["value": .array([])])
        try target.storeCloudSync.applyCloudRecords(records, switches: true)
        XCTAssertEqual(target.menuBarPresenter.effectiveMenuSelection, [])
        XCTAssertTrue(target.menuPresetsController.isModified)
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(try XCTUnwrap(target.menuPresetsController.active).selection, store: target),
                       [MenuQuotaMetric.selectionID(accountID: replica.id, windowID: "weekly")])
        records["s:menuQuotaSelection"] = .object(["value": .array([.object([
            "accountID": .string(target.storeCloudSync.cloudKey(replica)), "windowID": .string("weekly")
        ])])])
        try target.storeCloudSync.applyCloudRecords(records, switches: true)
        XCTAssertFalse(target.menuPresetsController.isModified)
    }

    @MainActor
    func testInvalidIncomingPresetStateDoesNotReplaceLocalPresets() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let store = fixture.store("target"); defer { store.stop() }
        let before = store.menuPresets, active = store.activeMenuPresetID
        let invalid = SyncJSON.object(["presets": .array([]), "activeID": .string(UUID().uuidString)])
        XCTAssertThrowsError(try store.storeCloudSync.applyCloudRecords(["s:menuPresets": .object(["value": invalid])], switches: true))
        XCTAssertEqual(store.menuPresets, before)
        XCTAssertEqual(store.activeMenuPresetID, active)
    }

    @MainActor
    func testMalformedPortableReferenceIsRejectedBeforeReplacingPresetState() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let store = fixture.store("target"); defer { store.stop() }
        let before = store.menuPresets
        let id = UUID()
        let value = SyncJSON.object([
            "presets": .array([.object([
                "id": .string(id.uuidString), "name": .string("无效引用"),
                "selection": .array([.object(["accountKey": .string("god:synthetic"), "suffix": .string("bad-suffix")])])
            ])]), "activeID": .string(id.uuidString)
        ])
        XCTAssertThrowsError(try store.storeCloudSync.applyCloudRecords(["s:menuPresets": .object(["value": value])], switches: true))
        XCTAssertEqual(store.menuPresets, before)
    }

    @MainActor
    func testRemovedAccountPresetRetainsPortableIdentityAcrossDiskAndOtherDevices() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let source = fixture.store("source"), target = fixture.store("target")
        defer { source.stop(); target.stop() }
        let original = fixture.account(), replica = fixture.account()
        source.accounts = [original]; target.accounts = [replica]
        let originalMetric = MenuQuotaMetric.selectionID(accountID: original.id, windowID: "weekly")
        source.menuQuotaSelection = [originalMetric]
        source.menuPresetsController.create(name: "保留账号")
        let wire = try source.storeCloudSync.exportCloudRecords()
        try target.storeCloudSync.applyCloudRecords(wire, switches: true)
        source.rememberedMenuMetrics = [MenuQuotaMetric(accountID: original.id, windowID: "weekly", accountName: "Synthetic", windowLabel: "Weekly", group: "default")]
        source.accounts = []
        source.menuBarPresenter.rememberMenuChoices()
        XCTAssertEqual(source.menuBarPresenter.effectiveMenuSelection, [originalMetric])
        XCTAssertFalse(source.menuPresetsController.isModified)
        XCTAssertEqual(try source.storeCloudSync.exportCloudRecords()["s:menuPresets"], wire["s:menuPresets"])
        // A reload must retain the removed account identity, not only in-memory aliases.
        source.menuPresetsController.load()
        let reexported = try source.storeCloudSync.exportCloudRecords()
        XCTAssertEqual(reexported["s:menuPresets"], wire["s:menuPresets"])
        try target.storeCloudSync.applyCloudRecords(reexported, switches: true)
        let replicaMetric = MenuQuotaMetric.selectionID(accountID: replica.id, windowID: "weekly")
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(try XCTUnwrap(target.menuPresetsController.active).selection, store: target), [replicaMetric])
        let returned = fixture.account()
        source.accounts = [returned]
        source.menuPresetsController.select(id: try XCTUnwrap(source.activeMenuPresetID))
        XCTAssertEqual(source.menuBarPresenter.effectiveMenuSelection, [MenuQuotaMetric.selectionID(accountID: returned.id, windowID: "weekly")])
        XCTAssertFalse(source.menuPresetsController.isModified)
    }

    @MainActor
    func testRepeatedPresetOnlySyncPreservesAbsentAccountLocalAlias() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let store = fixture.store("target"); defer { store.stop() }
        let account = fixture.account()
        store.accounts = [account]
        let metric = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")
        store.menuQuotaSelection = [metric]
        store.menuPresetsController.create(name: "保留本机引用")
        let wire = try MenuPresetsSync.encode(store: store)
        store.accounts = []
        for _ in 0..<2 {
            // A pending local pin edit excludes the selection record from this apply.
            try store.storeCloudSync.applyCloudRecords(["s:menuPresets": .object(["value": wire])], switches: true)
            XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [metric])
            XCTAssertEqual(MenuPresetsSync.resolvedSelection(try XCTUnwrap(store.menuPresetsController.active).selection, store: store), [metric])
            XCTAssertFalse(store.menuPresetsController.isModified)
            XCTAssertEqual(try MenuPresetsSync.encode(store: store), wire)
            let choices = try MenuPresetsSync.encodeMenuSelection(store: store)
            XCTAssertEqual(choices.array?.first?["accountID"], .string(store.storeCloudSync.cloudKey(account)))
            XCTAssertNil(choices.array?.first?["rawID"])
        }
        store.menuPresetsController.load()
        XCTAssertFalse(store.menuPresetsController.isModified, "The fallback survives a disk reload after repeated cloud applies")
    }

    @MainActor
    func testEquivalentPortableReferencesAreDeduplicatedAfterMapping() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let store = fixture.store("target"); defer { store.stop() }
        let account = fixture.account()
        store.accounts = [account]
        let raw = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")
        let retained = MenuPresetsSync.retainedSelection([raw], store: store)
        store.menuPresets = [MenuPreset(name: "去重", selection: [raw] + retained)]
        store.activeMenuPresetID = store.menuPresets.first?.id
        let value = try MenuPresetsSync.encode(store: store)
        XCTAssertEqual(value["presets"]?.array?.first?["selection"]?.array?.count, 1)
        store.menuQuotaSelection = Set([raw] + retained)
        XCTAssertEqual(try MenuPresetsSync.encodeMenuSelection(store: store).array?.count, 1)
    }

    @MainActor
    func testIncomingPresetProtectsRemovedAccountSelectionBeforePruning() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let store = fixture.store("target"); defer { store.stop() }
        let removed = fixture.account()
        let metric = MenuQuotaMetric.selectionID(accountID: removed.id, windowID: "weekly")
        store.rememberedMenuMetrics = [MenuQuotaMetric(accountID: removed.id, windowID: "weekly", accountName: "Synthetic", windowLabel: "Weekly", group: "default")]
        let id = UUID()
        let preset = SyncJSON.object(["presets": .array([.object([
            "id": .string(id.uuidString), "name": .string("已移除账号"), "selection": .array([.string(metric)])
        ])]), "activeID": .string(id.uuidString)])
        try store.storeCloudSync.applyCloudRecords([
            "s:menuPresets": .object(["value": preset]),
            "s:menuQuotaSelection": .object(["value": .array([.object(["rawID": .string(metric)])])])
        ], switches: true)
        XCTAssertEqual(store.menuQuotaSelection, [metric])
        XCTAssertFalse(store.menuPresetsController.isModified)
        XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), [metric])
    }

    @MainActor
    func testInvalidIncomingPresetDoesNotMutateOrPersistMenuSelection() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let store = fixture.store("target"); defer { store.stop() }
        let original = "synthetic-existing-selection"
        store.menuQuotaSelection = [original]
        store.menuBarPresenter.rememberMenuChoices()
        let invalid = SyncJSON.object(["presets": .array([]), "activeID": .string(UUID().uuidString)])
        XCTAssertThrowsError(try store.storeCloudSync.applyCloudRecords([
            "s:menuPresets": .object(["value": invalid]),
            "s:menuQuotaSelection": .object(["value": .array([])])
        ], switches: true))
        XCTAssertEqual(store.menuQuotaSelection, [original])
        XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), [original])
    }

    @MainActor
    func testInvalidSelectionRejectsWholeBatchWithoutMutatingLocalChoicesAndCanRecover() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let store = fixture.store("target"); defer { store.stop() }
        let account = fixture.account()
        store.accounts = [account]
        let original: Set<String> = [MenuQuotaMetric.selectionID(accountID: account.id, windowID: "existing"), account.id.uuidString + "#credits"]
        let valid = SyncJSON.object(["accountID": .string(store.storeCloudSync.cloudKey(account)), "windowID": .string("weekly")])
        let invalidChoices: [SyncJSON] = [
            .null, .string("unknown-format"), .object([:]),
            .object(["rawID": .number(42)]),
            .object(["accountID": .string("god:synthetic-preset-account")]),
            .object(["accountID": .number(42), "windowID": .string("weekly")]),
            .object(["accountID": .string("god:synthetic-preset-account"), "windowID": .null]),
            .object(["accountID": .string("god:synthetic-preset-account"), "windowID": .string("weekly"), "kind": .string("future-kind")]),
            .object(["accountID": .string("god:synthetic-preset-account"), "windowID": .string("weekly"), "kind": .number(42)])
        ]
        for invalid in invalidChoices {
            for choices in [[invalid], [valid, invalid], [invalid, valid]] {
                store.menuQuotaSelection = original
                store.menuBarPresenter.rememberMenuChoices()
                let savedChoices = store.defaults.stringArray(forKey: AppStore.menuSelectionKey)
                let savedMetrics = store.defaults.data(forKey: AppStore.menuMetricsKey)
                XCTAssertThrowsError(try MenuPresetsSync.decodeMenuSelection(choices, store: store), "Invalid choice: \(invalid)")
                XCTAssertThrowsError(try store.storeCloudSync.applyCloudRecords([
                    "s:menuQuotaSelection": .object(["value": .array(choices)])
                ], switches: true), "Invalid choice: \(invalid)")
                XCTAssertEqual(store.menuQuotaSelection, original)
                XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, original)
                XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), savedChoices)
                XCTAssertEqual(store.defaults.data(forKey: AppStore.menuMetricsKey), savedMetrics)

                let raw = "synthetic-retained-metric"
                let credits = SyncJSON.object(["accountID": .string(store.storeCloudSync.cloudKey(account)), "windowID": .string(""), "kind": .string("credits")])
                try store.storeCloudSync.applyCloudRecords([
                    "s:menuQuotaSelection": .object(["value": .array([valid, credits, .object(["rawID": .string(raw)])])])
                ], switches: true)
                let recovered: Set<String> = [MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly"), account.id.uuidString + "#credits", raw]
                XCTAssertEqual(store.menuQuotaSelection, recovered)
                XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), recovered.sorted())
            }
        }
        try store.storeCloudSync.applyCloudRecords([
            "s:menuQuotaSelection": .object(["value": .array([])])
        ], switches: true)
        XCTAssertEqual(store.menuQuotaSelection, [])
        XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), [], "An explicitly empty valid batch still clears the selection.")
    }

    @MainActor
    func testUnknownLocalMetricIDIsNotDroppedByPresetSync() throws {
        let fixture = try MenuPresetSyncFixture(); defer { fixture.remove() }
        let source = fixture.store("source"), target = fixture.store("target")
        defer { source.stop(); target.stop() }
        let unknown = MenuQuotaMetric.selectionID(accountID: UUID(), windowID: "unknown-window")
        source.menuQuotaSelection = [unknown]
        source.menuPresetsController.create(name: "保留组合")
        try target.storeCloudSync.applyCloudRecords(try source.storeCloudSync.exportCloudRecords(), switches: true)
        XCTAssertEqual(target.menuPresetsController.active?.selection, [unknown])
        XCTAssertEqual(target.menuBarPresenter.effectiveMenuSelection, [unknown])
        XCTAssertFalse(target.menuPresetsController.isModified)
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
