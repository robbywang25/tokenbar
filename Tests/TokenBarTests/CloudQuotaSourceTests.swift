import Foundation
import XCTest
@testable import TokenBar

final class CloudQuotaSourceTests: XCTestCase {
    func testCatalogLookupCoversFirstMiddleLastAndMissingIDs() async throws {
        let catalog = lookupCatalog((0..<1_000).map { ("account-\($0)", Double($0 % 101)) })
        let source = CloudQuotaSource.profileSources(directory: URL(fileURLWithPath: "/unused-cloud-fixture"))[0].source
        let cloud = CloudQuotaSource(source: source, catalog: catalog)
        for index in [0, 500, 999] {
            let reading = try await cloud.fetch(lookupAccount("account-\(index)"), range: .day)
            XCTAssertEqual(reading.windows.first?.remainingPercent, Double(index % 101))
        }
        await assertLookupUnavailable(cloud, id: "missing")
        XCTAssertEqual(try cloud.fetchCatalog().entries.count, 1_000)
    }

    func testCatalogIndexTracksInitializationReplacementMutationAndClearing() async throws {
        let source = CloudQuotaSource.profileSources(directory: URL(fileURLWithPath: "/unused-cloud-fixture"))[0].source
        var cloud = CloudQuotaSource(source: source)
        XCTAssertTrue(cloud.entriesByID.isEmpty)
        await assertLookupUnavailable(cloud, id: "kept")
        cloud.catalog = lookupCatalog([("removed", 10), ("kept", 20), ("kept", 99)])
        XCTAssertEqual(Set(cloud.entriesByID.keys), ["removed", "kept"])
        XCTAssertEqual(cloud.entriesByID["kept"]?.reading.windows.first?.remainingPercent, 20)
        let initialized = CloudQuotaSource(source: source, catalog: cloud.catalog)
        XCTAssertEqual(initialized.entriesByID["kept"]?.reading.windows.first?.remainingPercent, 20)
        let duplicate = try await initialized.fetch(lookupAccount("kept"), range: .day)
        XCTAssertEqual(duplicate.windows.first?.remainingPercent, 20)
        cloud.catalog = lookupCatalog([("kept", 30), ("added", 40)])
        XCTAssertEqual(Set(cloud.entriesByID.keys), ["kept", "added"])
        let updated = try await cloud.fetch(lookupAccount("kept"), range: .day)
        XCTAssertEqual(updated.windows.first?.remainingPercent, 30)
        let added = try await cloud.fetch(lookupAccount("added"), range: .day)
        XCTAssertEqual(added.windows.first?.remainingPercent, 40)
        await assertLookupUnavailable(cloud, id: "removed")
        cloud.catalog?.entries[0].reading.windows[0].remainingPercent = 50
        XCTAssertEqual(cloud.entriesByID["kept"]?.reading.windows.first?.remainingPercent, 50)
        cloud.catalog = nil
        XCTAssertTrue(cloud.entriesByID.isEmpty)
        await assertLookupUnavailable(cloud, id: "kept")
        cloud.catalog = lookupCatalog([])
        XCTAssertTrue(cloud.entriesByID.isEmpty)
        XCTAssertTrue(try cloud.fetchCatalog().entries.isEmpty)
        await assertLookupUnavailable(cloud, id: "added")
    }

    private func lookupCatalog(_ accounts: [(String, Double)]) -> SnapshotCatalog {
        SnapshotCatalog(entries: accounts.map { id, percent in
            SnapshotCatalog.Entry(id: id, serviceLabel: "Codex", reading: AccountReading(
                status: .connected, checkedAt: Date(timeIntervalSince1970: 1_792_065_600),
                windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent)]))
        })
    }

    private func lookupAccount(_ id: String) -> AccountConfig {
        AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile,
                      location: "/unused-cloud-fixture", sourceAccountID: id)
    }

    private func assertLookupUnavailable(_ cloud: CloudQuotaSource, id: String,
                                         file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await cloud.fetch(lookupAccount(id), range: .day)
            XCTFail("Missing entries must be unavailable", file: file, line: line)
        } catch {
            guard case ProviderError.unavailable = error else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
        }
    }

    @MainActor
    func testLegacyRelaysImportOnceWithoutChangingSourceAccountMenuOrHistoryIdentity() async throws {
        let f = try CloudQuotaFixture(); defer { f.remove() }
        var sources = CloudQuotaSource.profileSources(directory: f.cloud).map(\.source)
        sources[0].excludedAccountIDs = ["excluded-fixture"]
        var account = sources[0].connection
        account.id = UUID(); account.sourceAccountID = "god-fixture"; account.snapshotSourceID = sources[0].id
        account.serviceLabel = "Codex"
        let god = try f.payload([("god-fixture", 61)])
        let shared = try f.payload([("shared-fixture", 27)])
        let descriptors = try JSONEncoder().encode(sources)
        try f.write(god, name: "god-quotas.json")
        try f.write(shared, name: "synced-quotas.json")
        try f.write(descriptors, name: "snapshot-sources.json")
        let persistence = PersistenceStore(directory: f.cloud)
        try persistence.save([account], to: PersistenceFile<[AccountConfig]>(name: "accounts.json"))
        let reading = try XCTUnwrap(SnapshotCatalog.parse(god, source: SnapshotSource.locationKey(sources[0].connection), at: Date()).entries.first?.reading)
        try persistence.save([account.id.uuidString: ReadingCache(sourceSignature: AccountEmail.sourceSignature(account), reading: reading)], to: ReadingCache.file)
        var history = ResetCalendarHistory()
        let past = QuotaResetRecord(id: "weekly", label: "每周", group: "default", model: nil, resetsAt: f.observed.addingTimeInterval(-60))
        history.accounts[account.id] = ResetCalendarHistory.AccountHistory(sourceSignature: AccountEmail.sourceSignature(account), archived: [past])
        try persistence.save(history, to: AppStore.resetHistoryFile)
        let metric = MenuQuotaMetric(accountID: account.id, windowID: "weekly", accountName: "fixture@example.test", windowLabel: "每周", group: "default")
        f.cloudDefaults.set(try JSONEncoder().encode([metric]), forKey: "menuQuotaMetrics.v1")
        f.cloudDefaults.set([metric.id], forKey: AppStore.menuSelectionKey)
        let store = f.makeStore()
        await store.switchProfile(to: f.cloudProfile)
        XCTAssertEqual(store.godSourceID, UUID(uuidString: "3F7249E6-0318-4B72-B0F2-A13665A48747"))
        XCTAssertEqual(store.syncedSourceID, UUID(uuidString: "17E044E1-9BB1-4E35-B15B-324B149629DE"))
        XCTAssertEqual(store.accounts.first { $0.sourceAccountID == "god-fixture" }?.id, account.id)
        XCTAssertEqual(Set(store.accounts.map(\.sourceAccountID)), ["god-fixture", "shared-fixture"])
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [metric.id])
        XCTAssertTrue(store.resetCalendarHistory.accounts[account.id]?.archived.contains(past) == true)
        XCTAssertEqual(store.snapshotSources.first { $0.id == sources[0].id }?.excludedAccountIDs, ["excluded-fixture"])
        XCTAssertEqual(f.completedImports(), CloudQuotaSource.stableIDs)
        for (name, bytes) in [("god-quotas.json", god), ("synced-quotas.json", shared), ("snapshot-sources.json", descriptors)] {
            XCTAssertEqual(try Data(contentsOf: f.cloud.appendingPathComponent(name)), bytes, name)
        }
        let accountIDs = Set(store.accounts.map(\.id))
        try f.write(f.payload([("relay-must-be-ignored", 99)]), name: "god-quotas.json")
        try f.write(Data("malformed relay after migration".utf8), name: "synced-quotas.json")
        await store.switchProfile(to: f.localProfile)
        await store.switchProfile(to: f.cloudProfile)
        XCTAssertEqual(Set(store.accounts.map(\.id)), accountIDs)
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 61)
        XCTAssertEqual(store.menuBarPresenter.effectiveMenuSelection, [metric.id])
        XCTAssertTrue(store.resetCalendarHistory.accounts[account.id]?.archived.contains(past) == true)
        XCTAssertNil(store.cloudQuotaSources[CloudQuotaSource.godID]?.catalog, "The import receipt must prevent legacy relay re-reading.")
        await store.refreshScheduler.refresh()
        XCTAssertFalse(store.accounts.contains { $0.sourceAccountID == "relay-must-be-ignored" })
        XCTAssertEqual(try Data(contentsOf: f.cloud.appendingPathComponent("snapshot-sources.json")), descriptors)
    }

    @MainActor
    func testMemoryCatalogDiscoversAndRefreshesWithoutRelayFiles() async throws {
        let f = try CloudQuotaFixture(); defer { f.remove() }
        let store = f.makeStore()
        await store.switchProfile(to: f.cloudProfile)
        try store.feedCloudSnapshot(f.payload([("memory-first", 72)]), sourceID: CloudQuotaSource.godID)
        let account = try XCTUnwrap(store.accounts.first)
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 72)
        try store.feedCloudSnapshot(f.payload([("memory-first", 43), ("memory-new", 18)]), sourceID: CloudQuotaSource.godID)
        store.readingCache = [:]
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.first { $0.sourceAccountID == "memory-first" }?.id, account.id)
        XCTAssertEqual(Set(store.accounts.map(\.sourceAccountID)), ["memory-first", "memory-new"])
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 43)
        XCTAssertEqual(store.readings[account.id]?.status, .connected)
        XCTAssertFalse(f.exists("god-quotas.json"))
        XCTAssertFalse(f.exists("synced-quotas.json"))
        guard case let .loaded(cache) = PersistenceStore(directory: f.cloud).load(ReadingCache.file) else {
            return XCTFail("Memory readings must still use the normal persistence cache.")
        }
        XCTAssertEqual(cache[account.id.uuidString]?.reading?.windows.first?.remainingPercent, 43)
    }

    @MainActor
    func testMemoryFeedWorksWhenLegacyRelayIsMalformedAndNeverRewritesIt() async throws {
        let f = try CloudQuotaFixture(); defer { f.remove() }
        let bytes = Data("malformed legacy relay fixture".utf8)
        try f.write(bytes, name: "god-quotas.json")
        let store = f.makeStore()
        await store.switchProfile(to: f.cloudProfile)
        XCTAssertFalse(f.completedImports().contains(CloudQuotaSource.godID))
        try store.feedCloudSnapshot(f.payload([("memory-fixture", 36)]), sourceID: CloudQuotaSource.godID)
        let account = try XCTUnwrap(store.accounts.first)
        store.readingCache = [:]
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 36)
        XCTAssertEqual(store.readings[account.id]?.status, .connected)
        XCTAssertEqual(try Data(contentsOf: f.cloud.appendingPathComponent("god-quotas.json")), bytes)
        XCTAssertFalse(f.exists("synced-quotas.json"))
    }

    @MainActor
    func testCorruptAndSymlinkRelaysStayUntouchedAndMigrationRetriesAfterRepair() async throws {
        for symlink in [false, true] {
            let f = try CloudQuotaFixture(); defer { f.remove() }
            let target = f.root.appendingPathComponent("external-fixture.json")
            let bytes = try f.payload([("symlink-must-not-be-read", 91)])
            let relay = f.cloud.appendingPathComponent("god-quotas.json")
            if symlink {
                try bytes.write(to: target)
                try FileManager.default.createSymbolicLink(at: relay, withDestinationURL: target)
            } else { try f.write(Data("corrupt relay fixture".utf8), name: "god-quotas.json") }
            let store = f.makeStore()
            await store.switchProfile(to: f.cloudProfile)
            XCTAssertTrue(store.accounts.isEmpty)
            XCTAssertFalse(f.completedImports().contains(CloudQuotaSource.godID), "A rejected relay must not receive an import receipt.")
            XCTAssertNotNil(store.errorMessage)
            if symlink {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: relay.path), target.path)
                XCTAssertEqual(try Data(contentsOf: target), bytes)
            } else { XCTAssertEqual(try Data(contentsOf: relay), Data("corrupt relay fixture".utf8)) }
            try FileManager.default.removeItem(at: relay)
            let repaired = try f.payload([("repaired-fixture", 52)])
            try f.write(repaired, name: "god-quotas.json")
            await store.switchProfile(to: f.localProfile)
            await store.switchProfile(to: f.cloudProfile)
            XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["repaired-fixture"])
            let repairedAccount = try XCTUnwrap(store.accounts.first)
            XCTAssertEqual(store.readings[repairedAccount.id]?.windows.first?.remainingPercent, 52)
            XCTAssertEqual(f.completedImports(), CloudQuotaSource.stableIDs)
            XCTAssertEqual(try Data(contentsOf: relay), repaired)
        }
    }

    @MainActor
    func testMigrationReceiptsRequireDurableAccountsReadingsAndHistory() async throws {
        for blockedFile in ["accounts.json", ReadingCache.file.name, ResetCalendarHistory.fileName] {
            let f = try CloudQuotaFixture(); defer { f.remove() }
            try f.write(f.payload([("durable-fixture", 64)]), name: "god-quotas.json")
            let store = f.makeStore(); defer { store.stop() }
            await store.switchProfile(to: StoreProfile(directory: f.cloud, defaults: f.cloudDefaults))
            store.persistence.markUnreadable(name: blockedFile)
            store.installCloudSources(CloudQuotaSource.profileSources(directory: f.cloud))
            XCTAssertFalse(f.completedImports().contains(CloudQuotaSource.godID), blockedFile)
            XCTAssertTrue(f.completedImports().contains(CloudQuotaSource.sharedID), "An absent sibling can complete independently")
            XCTAssertNotNil(store.errorMessage, blockedFile)
            // A new persistence session retries the intact relay after the storage fault is repaired.
            await store.switchProfile(to: f.localProfile)
            await store.switchProfile(to: f.cloudProfile)
            XCTAssertEqual(f.completedImports(), CloudQuotaSource.stableIDs, blockedFile)
            let account = try XCTUnwrap(store.accounts.first, blockedFile)
            XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 64, blockedFile)
            let disk = PersistenceStore(directory: f.cloud)
            guard case .loaded(let accounts) = disk.load(PersistenceFile<[AccountConfig]>(name: "accounts.json")),
                  case .loaded(let readings) = disk.load(ReadingCache.file),
                  case .loaded(let history) = disk.load(AppStore.resetHistoryFile) else {
                XCTFail("The receipt requires all imported state on disk: " + blockedFile)
                continue
            }
            XCTAssertEqual(accounts.map(\.id), [account.id], blockedFile)
            XCTAssertEqual(readings[account.id.uuidString]?.reading?.windows.first?.remainingPercent, 64, blockedFile)
            XCTAssertFalse(history.accounts[account.id]?.pending.isEmpty ?? true, blockedFile)
        }
    }

    @MainActor
    func testMatchingMemorySnapshotStillRetriesFailedPersistence() async throws {
        let f = try CloudQuotaFixture(); defer { f.remove() }
        let store = f.makeStore(); defer { store.stop() }
        await store.switchProfile(to: f.cloudProfile)
        let payload = try f.payload([("retry-fixture", 48)])
        store.readingCacheMigrationBlocked = true
        XCTAssertThrowsError(try store.feedCloudSnapshot(payload, sourceID: CloudQuotaSource.godID))
        let account = try XCTUnwrap(store.accounts.first)
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 48)
        XCTAssertFalse(f.exists(ReadingCache.file.name))
        store.readingCacheMigrationBlocked = false
        try store.feedCloudSnapshot(payload, sourceID: CloudQuotaSource.godID)
        guard case .loaded(let readings) = store.persistence.load(ReadingCache.file) else {
            return XCTFail("An unchanged in-memory snapshot must retry its failed cache write")
        }
        XCTAssertEqual(readings[account.id.uuidString]?.reading?.windows.first?.remainingPercent, 48)
    }

    @MainActor
    func testSourceSettingsSaveCannotAcknowledgeUnfinishedImport() async throws {
        let f = try CloudQuotaFixture(); defer { f.remove() }
        try f.write(Data("unfinished relay fixture".utf8), name: "god-quotas.json")
        let store = f.makeStore(); defer { store.stop() }
        await store.switchProfile(to: f.cloudProfile)
        store.accountRegistry.setAccountDiscovery(CloudQuotaSource.godID, enabled: false)
        store.accountRegistry.setAccountDiscovery(CloudQuotaSource.godID, enabled: true)
        XCTAssertTrue(f.exists("cloud-sources.json"))
        XCTAssertFalse(f.completedImports().contains(CloudQuotaSource.godID))
        try f.write(f.payload([("settings-retry-fixture", 57)]), name: "god-quotas.json")
        await store.switchProfile(to: f.localProfile)
        await store.switchProfile(to: f.cloudProfile)
        XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["settings-retry-fixture"])
        XCTAssertEqual(f.completedImports(), CloudQuotaSource.stableIDs)
    }

    @MainActor
    func testEachRelayCompletesIndependentlyWithoutReplayingSuccessfulSibling() async throws {
        for failedID in [CloudQuotaSource.godID, CloudQuotaSource.sharedID] {
            let f = try CloudQuotaFixture(); defer { f.remove() }
            let failedFile = failedID == CloudQuotaSource.godID ? "god-quotas.json" : "synced-quotas.json"
            let successfulID = failedID == CloudQuotaSource.godID ? CloudQuotaSource.sharedID : CloudQuotaSource.godID
            let successfulFile = failedID == CloudQuotaSource.godID ? "synced-quotas.json" : "god-quotas.json"
            try f.write(Data("failed sibling fixture".utf8), name: failedFile)
            try f.write(f.payload([("successful-fixture", 38)]), name: successfulFile)
            let store = f.makeStore(); defer { store.stop() }
            await store.switchProfile(to: f.cloudProfile)
            XCTAssertEqual(f.completedImports(), [successfulID])
            let successfulAccount = try XCTUnwrap(store.accounts.first)
            XCTAssertEqual(successfulAccount.sourceAccountID, "successful-fixture")
            try f.write(f.payload([("must-not-replay-fixture", 99)]), name: successfulFile)
            try f.write(f.payload([("repaired-sibling-fixture", 51)]), name: failedFile)
            await store.switchProfile(to: f.localProfile)
            await store.switchProfile(to: f.cloudProfile)
            XCTAssertEqual(f.completedImports(), CloudQuotaSource.stableIDs)
            XCTAssertEqual(Set(store.accounts.map(\.sourceAccountID)), ["successful-fixture", "repaired-sibling-fixture"])
            XCTAssertEqual(store.readings[successfulAccount.id]?.windows.first?.remainingPercent, 38)
            XCTAssertNil(store.cloudQuotaSources[successfulID]?.catalog)
        }
    }

    @MainActor
    func testExistingSourceSettingsWithoutReceiptStillImportLegacyRelay() async throws {
        let f = try CloudQuotaFixture(); defer { f.remove() }
        var descriptors = CloudQuotaSource.profileSources(directory: f.cloud).map(\.source)
        descriptors[0].excludedAccountIDs = ["excluded-fixture"]
        try PersistenceStore(directory: f.cloud).save(descriptors, to: AppStore.cloudSourcesFile)
        try f.write(f.payload([("legacy-settings-fixture", 62), ("excluded-fixture", 12)]), name: "god-quotas.json")
        let store = f.makeStore(); defer { store.stop() }
        await store.switchProfile(to: f.cloudProfile)
        XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["legacy-settings-fixture"])
        XCTAssertEqual(f.completedImports(), CloudQuotaSource.stableIDs)
        XCTAssertEqual(store.snapshotSources.first { $0.id == CloudQuotaSource.godID }?.excludedAccountIDs, ["excluded-fixture"])
    }

}

@MainActor
private final class CloudQuotaFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudQuotaTests-" + UUID().uuidString)
    let localSuite = "CloudQuotaTests.local." + UUID().uuidString
    let cloudSuite = "CloudQuotaTests.cloud." + UUID().uuidString
    let observed = Date().addingTimeInterval(-2)
    var cloud: URL { root.appendingPathComponent("GodProfiles/fixture-digest") }
    var local: URL { root.appendingPathComponent("local") }
    var localDefaults: UserDefaults { UserDefaults(suiteName: localSuite)! }
    var cloudDefaults: UserDefaults { UserDefaults(suiteName: cloudSuite)! }
    var localProfile: StoreProfile { StoreProfile(directory: local, defaults: localDefaults) }
    var cloudProfile: StoreProfile { StoreProfile(directory: cloud, defaults: cloudDefaults, cloudSources: CloudQuotaSource.profileSources(directory: cloud)) }
    init() throws { try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true) }
    func makeStore() -> AppStore { AppStore(directory: local, startTimers: false, defaults: localDefaults) }
    func completedImports() -> Set<UUID> {
        guard case .loaded(let completed) = PersistenceStore(directory: cloud).load(AppStore.cloudRelayImportsFile) else { return [] }
        return completed
    }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: cloud.appendingPathComponent(name).path) }
    func write(_ bytes: Data, name: String) throws { try bytes.write(to: cloud.appendingPathComponent(name)) }
    func payload(_ accounts: [(String, Double)]) throws -> Data {
        let rows: [[String: Any]] = accounts.map { id, percent in
            ["id": id, "status": "connected", "serviceLabel": "Codex", "profile": ["email": id + "@example.test"],
             "lastSuccessAt": observed.timeIntervalSince1970,
             "windows": [["id": "weekly", "label": "每周", "remainingPercent": percent,
                          "startsAt": observed.addingTimeInterval(-3600).timeIntervalSince1970,
                          "resetsAt": observed.addingTimeInterval(3600).timeIntervalSince1970]]]
        }
        return try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "accounts": rows])
    }
    func remove() {
        localDefaults.removePersistentDomain(forName: localSuite)
        cloudDefaults.removePersistentDomain(forName: cloudSuite)
        try? FileManager.default.removeItem(at: root)
    }
}
