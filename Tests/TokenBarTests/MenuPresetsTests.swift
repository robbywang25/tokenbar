import Foundation
import XCTest
@testable import TokenBar

final class MenuPresetsTests: XCTestCase {
    @MainActor
    func testAutomaticDefaultDisappearingIsNotAnEditButExplicitDeselectionIs() throws {
        let fixture = try PresetFixture()
        defer { fixture.remove() }
        let account = fixture.account
        let store = fixture.store()
        defer { store.stop() }
        store.accounts = [account]
        store.setReading(AccountReading(status: .connected, checkedAt: store.now, lastSuccessAt: store.now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 80)]), for: account)
        store.menuBarPresenter.rememberMenuChoices()
        let preset = try XCTUnwrap(store.menuPresetsController.active)
        XCTAssertNil(store.menuQuotaSelection)
        store.accountRegistry.setAccountEnabled(account, enabled: false)
        XCTAssertFalse(store.menuPresetsController.isModified)
        store.menuPresetsController.saveActive()
        XCTAssertEqual(store.menuPresetsController.active, preset)
        store.menuQuotaSelection = []
        XCTAssertTrue(store.menuPresetsController.isModified)
        store.menuPresetsController.saveActive()
        XCTAssertEqual(store.menuPresetsController.active?.selection, [])
    }

    @MainActor
    func testUpgradeSeedsFromEffectiveDefaultAndKeepsLegacySelection() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let account = fixture.account
        try fixture.persistence.save([account], name: "accounts.json")
        let now = Date()
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 73)])
        try fixture.persistence.save([account.id: reading], name: "readings.json")
        let store = fixture.store(); defer { store.stop() }
        let selected = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "week")
        XCTAssertNil(store.menuQuotaSelection, "Migration keeps the existing automatic default semantics")
        XCTAssertEqual(store.menuPresets.map(\.name), ["工作", "生活"])
        XCTAssertEqual(store.menuPresets.map { MenuPresetsSync.resolvedSelection($0.selection, store: store) }, [[selected], [selected]])
        XCTAssertEqual(store.activeMenuPresetID, store.menuPresets[0].id)
        XCTAssertFalse(store.menuPresetsController.isModified)
        let restored = fixture.store(); defer { restored.stop() }
        XCTAssertEqual(restored.menuPresets, store.menuPresets, "Seeding is performed only once")
    }

    @MainActor
    func testUpgradeRespectsExplicitEmptyAndUnknownSelection() throws {
        for selection in [[], [UUID().uuidString + "/retired"]] {
            let fixture = try PresetFixture(); defer { fixture.remove() }
            fixture.defaults.set(selection, forKey: AppStore.menuSelectionKey)
            let store = fixture.store(); defer { store.stop() }
            XCTAssertEqual(store.menuPresets.map(\.selection), selection.isEmpty ? [] : [selection, selection])
            XCTAssertEqual(store.menuPresetsController.isAwaitingSeed, selection.isEmpty,
                           "Even an explicit empty selection waits for a nonempty selection before initial seeding")
            XCTAssertEqual(store.menuQuotaSelection, Set(selection))
            XCTAssertFalse(store.menuPresetsController.isModified)
        }
    }

    @MainActor
    func testSwitchDiscardSaveRenameAndDeleteActiveWithoutChangingSelection() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let initial = [MenuPreset(name: "工作", selection: []), MenuPreset(name: "生活", selection: [])]
        try fixture.persistence.save(MenuPresetState(presets: initial, activeID: initial[0].id), to: MenuPresetState.file)
        let store = fixture.store(); defer { store.stop() }
        store.accounts = [fixture.account]
        let now = Date()
        store.readings[fixture.account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 73)])
        let work = store.menuPresets[0], life = store.menuPresets[1]
        store.menuPresetsController.select(id: work.id)
        let metric = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first)
        store.menuBarPresenter.setMenuMetric(metric, enabled: true)
        XCTAssertTrue(store.menuPresetsController.isModified)
        store.menuPresetsController.select(id: life.id)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [])
        XCTAssertFalse(store.menuPresetsController.isModified)
        store.menuPresetsController.select(id: work.id)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [], "Switching discarded pending edits")
        store.menuBarPresenter.setMenuMetric(metric, enabled: true)
        store.menuPresetsController.saveActive()
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(try XCTUnwrap(store.menuPresetsController.active).selection, store: store), [metric.id])
        XCTAssertFalse(store.menuPresetsController.isModified)
        store.menuPresetsController.rename(id: work.id, name: "  专注  ")
        XCTAssertEqual(store.menuPresetsController.active?.name, "专注")
        store.menuPresetsController.create(name: "自选")
        let created = try XCTUnwrap(store.menuPresetsController.active)
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(created.selection, store: store), [metric.id])
        store.menuPresetsController.delete(id: created.id)
        XCTAssertNil(store.activeMenuPresetID)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [metric.id])
        XCTAssertFalse(store.menuPresetsController.isModified)
        for preset in store.menuPresets { store.menuPresetsController.delete(id: preset.id) }
        let restored = fixture.store(); defer { restored.stop() }
        XCTAssertEqual(restored.menuPresets, [], "An intentional empty list must not reseed")
        XCTAssertNil(restored.activeMenuPresetID)
        XCTAssertEqual(restored.menuQuotaSelection, [metric.id])
    }

    @MainActor
    func testDisabledAndUnavailableMetricsStayInPresetAndSelection() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        var account = fixture.account; account.enabled = false
        store.accounts = [account]
        let retired = MenuQuotaMetric.selectionID(accountID: account.id, windowID: "retired")
        let unknown = UUID().uuidString + "/missing"
        store.menuQuotaSelection = [retired, unknown]
        store.menuPresetsController.create(name: "保留")
        let preset = try XCTUnwrap(store.menuPresetsController.active)
        store.menuQuotaSelection = []
        store.menuPresetsController.select(id: preset.id)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [retired, unknown])
        XCTAssertEqual(store.menuBarPresenter.selectedMenuMetrics, [])
        XCTAssertEqual(MenuPresetsSync.resolvedSelection(store.menuPresetsController.active!.selection, store: store), [retired, unknown])
        XCTAssertFalse(store.menuPresetsController.isModified)
    }

    @MainActor
    func testPersistenceRoundTripPermissionsAndPendingEdits() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        store.menuQuotaSelection = []
        store.menuPresetsController.create(name: "合成组合")
        let id = try XCTUnwrap(store.activeMenuPresetID)
        store.menuQuotaSelection = [UUID().uuidString + "/unknown"]
        store.menuBarPresenter.rememberMenuChoices()
        let restored = fixture.store(); defer { restored.stop() }
        XCTAssertEqual(restored.activeMenuPresetID, id)
        XCTAssertEqual(restored.menuPresets, store.menuPresets)
        XCTAssertTrue(restored.menuPresetsController.isModified)
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.directory.appendingPathComponent("menu-presets.json").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: fixture.directory.path)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    @MainActor
    func testProfileIsolationAcrossLocalAndTwoGodProfiles() async throws {
        let local = try PresetFixture(), god = try PresetFixture(), other = try PresetFixture()
        defer { local.remove(); god.remove(); other.remove() }
        let store = local.store(); defer { store.stop() }
        store.menuPresetsController.create(name: "本机")
        let localState = store.menuPresets
        await store.switchProfile(to: StoreProfile(directory: god.directory, defaults: god.defaults))
        XCTAssertTrue(store.menuPresets.isEmpty, "An empty new profile defers initial presets")
        store.menuPresetsController.create(name: "云资料甲")
        let godState = store.menuPresets
        await store.switchProfile(to: StoreProfile(directory: other.directory, defaults: other.defaults))
        XCTAssertTrue(store.menuPresets.isEmpty, "An empty new profile defers initial presets")
        await store.switchProfile(to: StoreProfile(directory: local.directory, defaults: local.defaults))
        XCTAssertEqual(store.menuPresets, localState)
        await store.switchProfile(to: StoreProfile(directory: god.directory, defaults: god.defaults))
        XCTAssertEqual(store.menuPresets, godState)
        XCTAssertEqual(store.menuPresetsController.active?.name, "云资料甲")
    }

    @MainActor
    func testUnreadablePresetFileIsNotSeededOrOverwritten() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let url = fixture.directory.appendingPathComponent("menu-presets.json")
        let original = Data("{invalid synthetic data".utf8)
        try original.write(to: url)
        let store = fixture.store(); defer { store.stop() }
        XCTAssertEqual(store.menuPresets, [])
        XCTAssertTrue(store.issues.contains { $0.key == .menuPresetsUnreadable })
        store.menuPresetsController.create(name: "不可覆盖")
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(store.menuPresets, [])
        XCTAssertThrowsError(try store.storeCloudSync.exportCloudRecords(), "A failed read must not export an empty replacement")
    }

    @MainActor
    func testSymlinkUnknownSchemaAndOversizedFilesArePreserved() throws {
        for kind in ["symlink", "schema", "oversized"] {
            let fixture = try PresetFixture(); defer { fixture.remove() }
            let file = fixture.directory.appendingPathComponent("menu-presets.json")
            let original: Data
            if kind == "symlink" {
                original = Data("synthetic protected target".utf8)
                let target = fixture.directory.appendingPathComponent("target.json")
                try original.write(to: target)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            } else {
                original = kind == "schema" ? Data("{\"schemaVersion\":99,\"value\":{\"presets\":[]}}".utf8)
                    : Data(repeating: 32, count: 1_048_577)
                try original.write(to: file)
            }
            let store = fixture.store(); defer { store.stop() }
            XCTAssertTrue(store.issues.contains { $0.key == .menuPresetsUnreadable })
            store.menuPresetsController.create(name: "不可覆盖")
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(store.menuPresets, [])
        }
    }

    @MainActor
    func testInvalidNamesAndOversizedStateRejected() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        let state = store.menuPresets
        for name in ["", "   ", String(repeating: "名", count: 81), "行\n名"] { store.menuPresetsController.create(name: name) }
        XCTAssertEqual(store.menuPresets, state)
        XCTAssertThrowsError(try MenuPresetState(presets: [MenuPreset(name: "合成", selection: [String(repeating: "x", count: 8193)])], activeID: nil).validate())
    }

    @MainActor
    func testPresetLimitReportsRecoveryWithoutChangingSavedStateOrSelection() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let presets = (1...99).map { MenuPreset(name: "组合 \($0)", selection: []) }
        try fixture.persistence.save(MenuPresetState(presets: presets, activeID: presets[0].id), to: MenuPresetState.file)
        let store = fixture.store(); defer { store.stop() }
        store.menuQuotaSelection = ["synthetic-pending"]
        store.menuPresetsController.create(name: "第 100 个")
        XCTAssertEqual(store.menuPresets.count, 100, "The exact limit remains valid")
        let previous = store.menuPresetsController.state
        let selection = store.menuQuotaSelection
        let file = fixture.directory.appendingPathComponent("menu-presets.json")
        let original = try Data(contentsOf: file)
        var notifications = 0
        store.onSavedStateChange = { notifications += 1 }

        store.menuPresetsController.create(name: "第 101 个")

        XCTAssertEqual(store.issues.first { $0.key == .menuPresetsWriteFailed }?.text,
                       "菜单组合最多 100 个，请先删除一个组合再新建。")
        XCTAssertEqual(store.menuPresetsController.state, previous)
        XCTAssertEqual(store.menuQuotaSelection, selection)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(notifications, 0, "Rejected changes must not notify cloud sync")

        store.menuPresetsController.delete(id: presets[0].id)
        store.menuPresetsController.create(name: "重试成功")
        XCTAssertEqual(store.menuPresets.count, 100)
        XCTAssertEqual(store.menuPresetsController.active?.name, "重试成功")
        XCTAssertFalse(store.issues.contains { $0.key == .menuPresetsWriteFailed })
        XCTAssertEqual(store.menuQuotaSelection, selection)
        let restored = fixture.store(); defer { restored.stop() }
        XCTAssertEqual(restored.menuPresetsController.state, store.menuPresetsController.state)
    }

    @MainActor
    func testSelectionLimitReportsRecoveryForCreateAndSaveWithoutLosingPendingEdits() throws {
        for create in [true, false] {
            let fixture = try PresetFixture(); defer { fixture.remove() }
            let selection = Set((1...1_950).map { "synthetic-metric-\($0)" })
            let preset = MenuPreset(name: "原组合", selection: selection.sorted())
            try fixture.persistence.save(MenuPresetState(presets: [preset], activeID: preset.id), to: MenuPresetState.file)
            let store = fixture.store(); defer { store.stop() }
            store.menuQuotaSelection = selection
            store.menuPresetsController.saveActive()
            XCTAssertEqual(store.menuPresetsController.active?.selection.count, 1_950)
            XCTAssertFalse(store.issues.contains { $0.key == .menuPresetsWriteFailed })
            store.menuQuotaSelection = selection.union(["synthetic-extra"])
            let pending = store.menuQuotaSelection
            let previous = store.menuPresetsController.state
            let file = fixture.directory.appendingPathComponent("menu-presets.json")
            let original = try Data(contentsOf: file)
            var notifications = 0
            store.onSavedStateChange = { notifications += 1 }

            if create { store.menuPresetsController.create(name: "新组合") }
            else { store.menuPresetsController.saveActive() }

            XCTAssertEqual(store.issues.first { $0.key == .menuPresetsWriteFailed }?.text,
                           "每个菜单组合最多 1,950 个选项，请减少选中的指标后重试。")
            XCTAssertEqual(store.menuPresetsController.state, previous)
            XCTAssertEqual(store.menuQuotaSelection, pending)
            XCTAssertTrue(store.menuPresetsController.isModified)
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(notifications, 0)

            store.menuQuotaSelection = selection
            if create { store.menuPresetsController.create(name: "新组合") }
            else { store.menuPresetsController.saveActive() }
            XCTAssertEqual(store.menuPresetsController.active?.selection.count, 1_950)
            XCTAssertEqual(store.menuPresets.count, create ? 2 : 1)
            XCTAssertFalse(store.issues.contains { $0.key == .menuPresetsWriteFailed })
            XCTAssertFalse(store.menuPresetsController.isModified)
            XCTAssertEqual(notifications, 1)
            let restored = fixture.store(); defer { restored.stop() }
            XCTAssertEqual(restored.menuPresetsController.state, store.menuPresetsController.state)
        }
    }

    @MainActor
    func testSwitchMarksBothCloudRecordsDirtyAfterPersistingSelection() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        store.menuQuotaSelection = ["synthetic-work"]
        store.menuPresetsController.create(name: "工作")
        store.menuQuotaSelection = ["synthetic-life"]
        store.menuPresetsController.create(name: "生活")
        let life = try XCTUnwrap(store.activeMenuPresetID)
        let work = store.menuPresets[0].id
        let baseline = try store.storeCloudSync.exportCloudRecords()
        var journal = GodSyncJournal(baseline: baseline, initialized: true)
        var callbacks = 0
        store.onSavedStateChange = {
            callbacks += 1
            XCTAssertEqual(store.defaults.stringArray(forKey: AppStore.menuSelectionKey), ["synthetic-work"])
            if case .loaded(let saved) = fixture.persistence.load(MenuPresetState.file) {
                XCTAssertEqual(saved.activeID, work)
            } else { XCTFail("The active preset must be saved before notifying sync") }
            journal.capture(try! store.storeCloudSync.exportCloudRecords(), switches: true)
        }
        store.menuPresetsController.select(id: work)
        XCTAssertEqual(callbacks, 1)
        XCTAssertEqual(Set(journal.patch().operations.map(\.key)), ["s:menuPresets", "s:menuQuotaSelection"])
        store.loadDemo()
        store.menuPresetsController.select(id: life)
        XCTAssertEqual(callbacks, 1, "Demo never schedules a real profile push")
    }

    @MainActor
    func testFreshInstallDefersUntilFirstReadingAndSeedsMatchingSelectionOnce() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        XCTAssertTrue(store.menuPresets.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("menu-presets.json").path))
        XCTAssertNil(try store.storeCloudSync.exportCloudRecords()["s:menuPresets"], "An unknown seed must not overwrite cloud presets")
        store.accounts = [fixture.account]
        store.menuBarPresenter.rememberMenuChoices()
        XCTAssertTrue(store.menuPresets.isEmpty)
        let now = Date()
        store.setReading(AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 73)]), for: fixture.account)
        store.menuBarPresenter.rememberMenuChoices()
        XCTAssertEqual(store.menuPresets.map(\.name), ["工作", "生活"])
        XCTAssertEqual(store.menuPresetsController.active?.name, "工作")
        XCTAssertFalse(store.menuPresetsController.isModified)
        let selection = store.menuBarPresenter.effectiveMenuSelection, seeded = store.menuPresets
        for preset in seeded {
            store.menuPresetsController.select(id: preset.id)
            XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, selection)
            XCTAssertFalse(store.menuPresetsController.isModified)
        }
        store.menuBarPresenter.rememberMenuChoices()
        XCTAssertEqual(store.menuPresets, seeded, "Later refreshes do not replace the initial presets")
    }

    @MainActor
    func testGodProfileWaitsForLegacyCloudSelectionBeforeSeeding() async throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        fixture.defaults.set(["synthetic-before-cloud"], forKey: AppStore.menuSelectionKey)
        let store = fixture.store(); defer { store.stop() }
        try fixture.persistence.remove(MenuPresetState.file)
        await store.switchProfile(to: StoreProfile(directory: fixture.directory, defaults: fixture.defaults,
                                                   waitForInitialCloudApply: true))
        XCTAssertTrue(store.menuPresets.isEmpty)
        store.menuBarPresenter.rememberMenuChoices()
        XCTAssertTrue(store.menuPresets.isEmpty)
        XCTAssertNil(try store.storeCloudSync.exportCloudRecords()["s:menuPresets"])
        try store.storeCloudSync.applyCloudRecords(["s:menuQuotaSelection": .object(["value": .array([
            .object(["rawID": .string("synthetic-cloud-selection")])
        ])])], switches: true)
        XCTAssertEqual(store.menuPresets.map(\.selection), [["synthetic-cloud-selection"], ["synthetic-cloud-selection"]])
        XCTAssertFalse(store.menuPresetsController.isModified)
        XCTAssertFalse(store.menuPresetsController.waitingForInitialCloudApply)
    }

    @MainActor
    func testGodRemotePresetsWinAndIntentionalEmptyListNeverReseeds() async throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        await store.switchProfile(to: StoreProfile(directory: fixture.directory, defaults: fixture.defaults,
                                                   waitForInitialCloudApply: true))
        store.menuQuotaSelection = ["synthetic-local"]
        store.menuBarPresenter.rememberMenuChoices()
        let id = UUID()
        let remote = SyncJSON.object(["presets": .array([.object([
            "id": .string(id.uuidString), "name": .string("远端组合"), "selection": .array([.string("synthetic-remote")])
        ])]), "activeID": .string(id.uuidString)])
        try store.storeCloudSync.applyCloudRecords([
            "s:menuPresets": .object(["value": remote]),
            "s:menuQuotaSelection": .object(["value": .array([.object(["rawID": .string("synthetic-remote")])])])
        ], switches: true)
        XCTAssertEqual(store.menuPresets.map(\.name), ["远端组合"])
        XCTAssertEqual(store.activeMenuPresetID, id)
        XCTAssertFalse(store.menuPresetsController.isModified)
        try store.storeCloudSync.applyCloudRecords(["s:menuPresets": .object(["value": .object(["presets": .array([])])])], switches: true)
        store.menuBarPresenter.rememberMenuChoices()
        XCTAssertTrue(store.menuPresets.isEmpty)
        store.menuPresetsController.load()
        XCTAssertTrue(store.menuPresets.isEmpty)
        XCTAssertFalse(store.menuPresetsController.isAwaitingSeed)
    }

    @MainActor
    func testFailedFirstCloudApplyDoesNotUnlockSeedingAndSwitchSyncOffUsesLocalSelection() async throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        await store.switchProfile(to: StoreProfile(directory: fixture.directory, defaults: fixture.defaults,
                                                   waitForInitialCloudApply: true))
        store.menuQuotaSelection = ["synthetic-local"]
        XCTAssertThrowsError(try store.storeCloudSync.applyCloudRecords(["s:menuPresets": .object(["value": .object([
            "presets": .array([]), "activeID": .string(UUID().uuidString)
        ])])], switches: true))
        store.menuBarPresenter.rememberMenuChoices()
        XCTAssertTrue(store.menuPresets.isEmpty)
        XCTAssertTrue(store.menuPresetsController.waitingForInitialCloudApply)
        try store.storeCloudSync.applyCloudRecords([:], switches: false)
        XCTAssertEqual(store.menuPresetsController.active?.selection, ["synthetic-local"])
        XCTAssertFalse(store.menuPresetsController.isModified)
    }

    @MainActor
    func testQuarantinedUpgradeReadingNeverSeedsTheAutomaticDefault() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        var account = fixture.account
        let source = UUID(); account.snapshotSourceID = source
        fixture.defaults.set([source.uuidString], forKey: "blockedQuotaSourceIDs.v1")
        try fixture.persistence.save([account], name: "accounts.json")
        let now = Date()
        try fixture.persistence.save([account.id: AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 73)])], name: "readings.json")
        let store = fixture.store(); defer { store.stop() }
        XCTAssertEqual(store.readings[account.id]?.status, .needsAuth)
        XCTAssertTrue(store.menuBarPresenter.effectiveMenuSelection.isEmpty)
        XCTAssertTrue(store.menuPresets.isEmpty)
        XCTAssertTrue(store.menuPresetsController.isAwaitingSeed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("menu-presets.json").path))
    }

    @MainActor
    func testUntrimmedNamesInDecodedLocalAndRemoteStateAreRejectedWithoutOverwriting() throws {
        for name in ["\n工作", "生活\t", "工作" + String(repeating: " ", count: 10_000)] {
            let fixture = try PresetFixture(); defer { fixture.remove() }
            let id = UUID()
            let state = MenuPresetState(presets: [MenuPreset(id: id, name: name, selection: [])], activeID: id)
            XCTAssertThrowsError(try state.validate())
            let value = try SyncJSON.encode(state)
            let data = try JSONEncoder().encode(SyncJSON.object(["schemaVersion": .number(1), "value": value]))
            let file = fixture.directory.appendingPathComponent("menu-presets.json")
            try data.write(to: file)
            let store = fixture.store(); defer { store.stop() }
            XCTAssertTrue(store.issues.contains { $0.key == .menuPresetsUnreadable })
            XCTAssertEqual(try Data(contentsOf: file), data)
            try FileManager.default.removeItem(at: file)
            let recovered = fixture.store(); defer { recovered.stop() }
            recovered.menuPresetsController.create(name: "保留")
            let original = recovered.menuPresets
            let saved = try Data(contentsOf: file)
            XCTAssertThrowsError(try recovered.storeCloudSync.applyCloudRecords(["s:menuPresets": .object(["value": value])], switches: true))
            XCTAssertEqual(recovered.menuPresets, original)
            XCTAssertEqual(try Data(contentsOf: file), saved)
        }
    }

    @MainActor
    func testDemoHidesRealPresetsAndExitRestoresThemWithoutWritingDemoEdits() throws {
        let fixture = try PresetFixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        store.menuQuotaSelection = ["synthetic-real"]
        store.menuBarPresenter.rememberMenuChoices()
        store.menuPresetsController.rename(id: try XCTUnwrap(store.activeMenuPresetID), name: "私人组合")
        let presets = store.menuPresets, active = store.activeMenuPresetID
        let file = fixture.directory.appendingPathComponent("menu-presets.json")
        let original = try Data(contentsOf: file)
        var capturedPresets: [[MenuPreset]] = []
        store.onSavedStateChange = { capturedPresets.append(store.menuPresets) }
        store.loadDemo()
        XCTAssertTrue(store.menuPresets.isEmpty)
        XCTAssertNil(store.activeMenuPresetID)
        XCTAssertFalse(store.menuPresetsController.isModified)
        let demoSelection = store.menuBarPresenter.effectiveMenuSelection
        XCTAssertFalse(demoSelection.isEmpty)
        store.menuPresetsController.select(id: try XCTUnwrap(active))
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, demoSelection)
        store.menuPresetsController.create(name: "演示组合")
        XCTAssertEqual(try Data(contentsOf: file), original)
        store.exitDemo()
        XCTAssertEqual(store.menuPresets, presets)
        XCTAssertEqual(store.activeMenuPresetID, active)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, ["synthetic-real"])
        XCTAssertFalse(store.menuPresetsController.isModified)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(capturedPresets, [presets], "Exit publishes only the fully restored profile")
    }
}

private struct PresetFixture {
    let directory: URL
    let defaults: UserDefaults
    let suite = "TokenBar.MenuPresetsTests." + UUID().uuidString
    let account = AccountConfig(provider: .snapshot, name: "Synthetic", method: .snapshotFile,
        location: "/synthetic/preset-source", serviceLabel: "Codex 1")
    var persistence: PersistenceStore { PersistenceStore(directory: directory) }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: suite)!
    }

    @MainActor func store() -> AppStore {
        let client = ProviderClient(credentialReader: { _, _ in XCTFail("No credentials expected"); throw ProviderError.needsAuth },
            credentialKeychain: OAuthFakeKeychain(),
            httpReader: { _ in XCTFail("No network expected"); throw ProviderError.unavailable },
            sshReader: { _ in XCTFail("No SSH expected"); throw ProviderError.unavailable })
        return AppStore(directory: directory, client: client, startTimers: false, defaults: defaults)
    }
    func remove() { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
}
