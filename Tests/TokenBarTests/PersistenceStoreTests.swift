import Darwin
import Foundation
import XCTest
@testable import TokenBar

final class PersistenceStoreTests: XCTestCase {
    private struct Record: Codable, Equatable { var count: Int }
    private let file = PersistenceFile<Record>(name: "fixture.json")

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TokenBarPersistence-\(UUID().uuidString)")
    }

    @MainActor
    func testMissingAccountsPreserveReadingCacheUntilMatchingAccountsAreRestored() throws {
        let fixture = try ReadingCacheFixture()
        defer { fixture.remove() }
        let original = try Data(contentsOf: fixture.cacheURL)
        let store = AppStore(directory: fixture.root, startTimers: false, defaults: fixture.defaults)
        defer { store.stop() }
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.readings.isEmpty, "Orphaned cache must remain hidden")
        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL), original)
        XCTAssertTrue(store.storePersistence.persistReadings())
        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL), original, "Later saves must also preserve orphaned cache")
        XCTAssertNil(store.persistence.writeCounts[ReadingCache.file.name])

        try PersistenceStore(directory: fixture.root).save([fixture.account], name: "accounts.json")
        let restored = AppStore(directory: fixture.root, startTimers: false, defaults: fixture.defaults)
        defer { restored.stop() }
        XCTAssertEqual(restored.accounts, [fixture.account])
        XCTAssertEqual(restored.readings[fixture.account.id], fixture.reading)
    }

    @MainActor
    func testUnsavedNonemptyAccountsPreserveReadingCache() throws {
        let fixture = try ReadingCacheFixture()
        defer { fixture.remove() }
        let original = try Data(contentsOf: fixture.cacheURL)
        let store = AppStore(directory: fixture.root, startTimers: false, defaults: fixture.defaults)
        defer { store.stop() }
        store.accounts = [AccountConfig(provider: .snapshot, name: "Unsaved", method: .snapshotFile,
            location: "/tmp/unsaved-quota.json")]
        let cached = ReadingCache(sourceSignature: AccountEmail.sourceSignature(fixture.account), reading: fixture.reading)
        store.readingCache[fixture.account.id] = cached

        XCTAssertTrue(store.storePersistence.persistReadings())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("accounts.json").path))
        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL), original)
        XCTAssertEqual(store.readingCache[fixture.account.id], cached, "Do not filter memory before accounts are saved")
        XCTAssertNil(store.persistence.writeCounts[ReadingCache.file.name])
    }

    @MainActor
    func testFailedAccountSavePreservesReadingCacheUntilSuccessfulRetry() throws {
        let fixture = try ReadingCacheFixture()
        defer { fixture.remove() }
        let original = try Data(contentsOf: fixture.cacheURL)
        let store = AppStore(directory: fixture.root, startTimers: false, defaults: fixture.defaults)
        defer { store.stop() }
        store.accounts = [AccountConfig(provider: .snapshot, name: "Pending", method: .snapshotFile,
            location: "/tmp/pending-quota.json")]
        let location = store.accounts[0].location
        // Exceed the file size limit to fail the real save before accounts.json is created.
        store.accounts[0].location = String(repeating: "x", count: 2_097_152)
        XCTAssertThrowsError(try store.storePersistence.save(store.accounts, name: "accounts.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("accounts.json").path))

        store.accounts[0].location = location
        XCTAssertTrue(store.storePersistence.persistReadings())
        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL), original)
        XCTAssertNil(store.persistence.writeCounts[ReadingCache.file.name])

        try store.storePersistence.save(store.accounts, name: "accounts.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("accounts.json").path))
        XCTAssertTrue(store.storePersistence.persistReadings())
        guard case .loaded(let cache) = PersistenceStore(directory: fixture.root).load(ReadingCache.file) else {
            return XCTFail("Expected readable cache")
        }
        XCTAssertTrue(cache.isEmpty, "Successfully saved replacement accounts allow orphan cleanup")
    }

    @MainActor
    func testExistingEmptyAccountsStillCleanReadingCache() throws {
        let fixture = try ReadingCacheFixture()
        defer { fixture.remove() }
        try PersistenceStore(directory: fixture.root).save([AccountConfig](), name: "accounts.json")
        let store = AppStore(directory: fixture.root, startTimers: false, defaults: fixture.defaults)
        defer { store.stop() }
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.readings.isEmpty)
        guard case .loaded(let cache) = PersistenceStore(directory: fixture.root).load(ReadingCache.file) else {
            return XCTFail("Expected readable cache")
        }
        XCTAssertTrue(cache.isEmpty)
    }

    @MainActor
    func testSavingExplicitEmptyAccountsAfterMissingFileAllowsCacheCleanup() throws {
        let fixture = try ReadingCacheFixture()
        defer { fixture.remove() }
        let store = AppStore(directory: fixture.root, startTimers: false, defaults: fixture.defaults)
        defer { store.stop() }
        try store.storePersistence.save([AccountConfig](), name: "accounts.json")
        XCTAssertTrue(store.storePersistence.persistReadings())
        guard case .loaded(let cache) = PersistenceStore(directory: fixture.root).load(ReadingCache.file) else {
            return XCTFail("Expected readable cache")
        }
        XCTAssertTrue(cache.isEmpty)
    }

    func testMissingAndLegacyFormatRoundTrip() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(directory: directory)
        guard case .missing = store.load(file) else { return XCTFail("Expected missing state") }
        XCTAssertTrue(try store.save(Record(count: 3), to: file))
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(file.name))) as? [String: Int]
        XCTAssertEqual(raw, ["count": 3])
        guard case let .loaded(value) = PersistenceStore(directory: directory).load(file) else { return XCTFail("Expected legacy record") }
        XCTAssertEqual(value, Record(count: 3))
    }

    func testCorruptFileIsPreservedAndStaysBlockedUntilNewStore() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(file.name)
        let corrupt = Data("{broken".utf8)
        try corrupt.write(to: url)
        let store = PersistenceStore(directory: directory)
        guard case .unreadable = store.load(file) else { return XCTFail("Expected unreadable") }
        XCTAssertThrowsError(try store.save(Record(count: 1), to: file))
        XCTAssertThrowsError(try store.save(Record(count: 1), name: file.name))
        XCTAssertThrowsError(try store.remove(file))
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        try JSONEncoder().encode(Record(count: 2)).write(to: url)
        guard case .unreadable = store.load(file) else { return XCTFail("Quarantine must last for store lifetime") }
        guard case .loaded = PersistenceStore(directory: directory).load(file) else { return XCTFail("New store may read repaired state") }
    }

    func testSemanticValidationAlsoQuarantinesOriginal() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(directory: directory)
        try store.save(Record(count: -1), to: file)
        let validated = PersistenceFile<Record>(name: file.name, validate: { value in
            if value.count < 0 { throw PersistenceError.invalidFile }
        })
        guard case .unreadable = store.load(validated) else { return XCTFail("Expected invalid record") }
        XCTAssertThrowsError(try store.save(Record(count: 1), to: file))
    }

    func testNewFileEnvelopeRoundTripsAndUnknownVersionBlocksWrites() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(directory: directory)
        let versioned = PersistenceFile<Record>(name: "new-cache.json", schemaVersion: 1)
        try store.save(Record(count: 7), to: versioned)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(versioned.name))) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual((object["value"] as? [String: Int])?["count"], 7)
        guard case let .loaded(value) = store.load(versioned) else { return XCTFail("Expected versioned record") }
        XCTAssertEqual(value.count, 7)
        let future = PersistenceFile<Record>(name: versioned.name, schemaVersion: 2)
        guard case .unreadable = store.load(future) else { return XCTFail("Unexpected version must be unreadable") }
        XCTAssertThrowsError(try store.save(Record(count: 8), to: versioned))
    }

    func testUnchangedBytesSkipAtomicReplacementIncludingAfterReload() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(directory: directory)
        let value = Record(count: 4)
        XCTAssertTrue(try store.save(value, to: file))
        let url = directory.appendingPathComponent(file.name)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertFalse(try store.save(value, to: file))
        let restored = PersistenceStore(directory: directory)
        guard case .loaded = restored.load(file) else { return XCTFail("Expected record") }
        XCTAssertFalse(try restored.save(value, to: file))
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        XCTAssertTrue(try restored.save(Record(count: 5), to: file))
    }

    func testWritesHavePrivateDirectoryAndFilePermissions() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try PersistenceStore(directory: directory).save(Record(count: 1), to: file)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file.name).path)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [file.name])
    }

    func testAtomicWriteSynchronizesFileBeforeRenameAndDirectoryAfterward() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let operations = RecordingFileOperations()
        let store = PersistenceStore(directory: directory, fileOperations: operations)
        let value = Record(count: 4)
        let url = directory.appendingPathComponent(file.name)
        operations.beforeOperation = { operation in
            switch operation {
            case .fileSync:
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
                let temporary = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
                let written = try JSONDecoder().decode(Record.self, from: Data(contentsOf: directory.appendingPathComponent(temporary)))
                XCTAssertEqual(written, value)
            case .directorySync:
                XCTAssertEqual(try JSONDecoder().decode(Record.self, from: Data(contentsOf: url)), value)
            case .rename: break
            }
        }
        XCTAssertTrue(try store.save(value, to: file))
        XCTAssertEqual(operations.events, [.fileSync, .rename, .directorySync])
        XCTAssertEqual(store.writeCounts[file.name], 1)
        XCTAssertEqual(store.writeBytes[file.name], try Data(contentsOf: url).count)
        operations.events.removeAll()
        XCTAssertFalse(try store.save(value, to: file))
        XCTAssertTrue(operations.events.isEmpty, "Unchanged durable bytes must skip sync I/O")
        let restored = PersistenceStore(directory: directory, fileOperations: operations)
        guard case .loaded = restored.load(file) else { return XCTFail("Expected saved record") }
        XCTAssertFalse(try restored.save(value, to: file))
        XCTAssertTrue(operations.events.isEmpty)
    }

    func testFileSyncFailurePreservesOriginalAndCleansTemporaryFileBeforeRetry() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let operations = RecordingFileOperations()
        let store = PersistenceStore(directory: directory, fileOperations: operations)
        try store.save(Record(count: 1), to: file)
        let url = directory.appendingPathComponent(file.name)
        let original = try Data(contentsOf: url)
        let bytes = store.writeBytes[file.name]
        operations.events.removeAll()
        operations.failure = .fileSync
        XCTAssertThrowsError(try store.save(Record(count: 2), to: file)) { error in
            guard case PersistenceError.unavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(operations.events, [.fileSync])
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [file.name])
        XCTAssertEqual(store.writeCounts[file.name], 1)
        XCTAssertEqual(store.writeBytes[file.name], bytes)
        operations.failure = nil
        operations.events.removeAll()
        XCTAssertTrue(try store.save(Record(count: 2), to: file))
        XCTAssertEqual(operations.events, [.fileSync, .rename, .directorySync])
        XCTAssertEqual(store.writeCounts[file.name], 2)
        XCTAssertEqual(try JSONDecoder().decode(Record.self, from: Data(contentsOf: url)), Record(count: 2))
    }

    func testDirectorySyncFailureIsNotCountedAndIdenticalBytesRetryAfterLoad() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let operations = RecordingFileOperations()
        let store = PersistenceStore(directory: directory, fileOperations: operations)
        operations.failure = .directorySync
        let value = Record(count: 9)
        for _ in 0..<2 {
            operations.events.removeAll()
            XCTAssertThrowsError(try store.save(value, to: file)) { error in
                guard case PersistenceError.unavailable = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertEqual(operations.events, [.fileSync, .rename, .directorySync])
            XCTAssertNil(store.writeCounts[file.name])
            XCTAssertNil(store.writeBytes[file.name])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [file.name])
            guard case let .loaded(actual) = store.load(file) else { return XCTFail("Rename has already installed the file") }
            XCTAssertEqual(actual, value)
        }
        operations.failure = nil
        operations.events.removeAll()
        XCTAssertTrue(try store.save(value, to: file))
        XCTAssertEqual(operations.events, [.fileSync, .rename, .directorySync])
        XCTAssertEqual(store.writeCounts[file.name], 1)
        operations.events.removeAll()
        XCTAssertFalse(try store.save(value, to: file))
        XCTAssertTrue(operations.events.isEmpty)
    }

    func testDirectorySyncFailureAllowsRestoringPreviouslyCachedValue() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let operations = RecordingFileOperations()
        let store = PersistenceStore(directory: directory, fileOperations: operations)
        let original = Record(count: 1)
        let replacement = Record(count: 2)
        let url = directory.appendingPathComponent(file.name)
        XCTAssertTrue(try store.save(original, to: file))
        let originalBytes = try Data(contentsOf: url)

        operations.failure = .directorySync
        operations.events.removeAll()
        XCTAssertThrowsError(try store.save(replacement, to: file))
        XCTAssertEqual(operations.events, [.fileSync, .rename, .directorySync])
        XCTAssertEqual(try JSONDecoder().decode(Record.self, from: Data(contentsOf: url)), replacement)
        XCTAssertEqual(store.writeCounts[file.name], 1)
        XCTAssertEqual(store.writeBytes[file.name], originalBytes.count)

        // Do not load first: retain the original value in the encoding cache.
        operations.failure = nil
        operations.events.removeAll()
        XCTAssertTrue(try store.save(original, to: file))
        XCTAssertEqual(operations.events, [.fileSync, .rename, .directorySync])
        XCTAssertEqual(try Data(contentsOf: url), originalBytes)
        XCTAssertEqual(store.writeCounts[file.name], 2)
        XCTAssertEqual(store.writeBytes[file.name], originalBytes.count * 2)
        guard case let .loaded(restored) = PersistenceStore(directory: directory).load(file) else {
            return XCTFail("A new store must read the restored original")
        }
        XCTAssertEqual(restored, original)
        operations.events.removeAll()
        XCTAssertFalse(try store.save(original, to: file))
        XCTAssertTrue(operations.events.isEmpty)
    }

    func testRenameFailureAfterFileSyncPreservesOriginalAndAllowsRetry() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let operations = RecordingFileOperations()
        let store = PersistenceStore(directory: directory, fileOperations: operations)
        try store.save(Record(count: 1), to: file)
        let original = try Data(contentsOf: directory.appendingPathComponent(file.name))
        operations.events.removeAll()
        operations.failure = .rename
        XCTAssertThrowsError(try store.save(Record(count: 2), to: file))
        XCTAssertEqual(operations.events, [.fileSync, .rename])
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(file.name)), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [file.name])
        XCTAssertEqual(store.writeCounts[file.name], 1)
        operations.failure = nil
        operations.events.removeAll()
        XCTAssertTrue(try store.save(Record(count: 2), to: file))
        XCTAssertEqual(operations.events, [.fileSync, .rename, .directorySync])
    }

    func testReadAndWriteSizeCapsPreserveOriginal() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(directory: directory)
        let small = PersistenceFile<Record>(name: file.name, maximumBytes: 4)
        XCTAssertThrowsError(try store.save(Record(count: 3), to: small))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        try store.save(Record(count: 3), to: file)
        let original = try Data(contentsOf: directory.appendingPathComponent(file.name))
        guard case .unreadable = store.load(small) else { return XCTFail("Expected size rejection") }
        XCTAssertThrowsError(try store.save(Record(count: 5), to: file))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(file.name)), original)
    }

    func testSymlinkStateFileNeverReadsWritesOrRemovesTarget() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("target.json")
        let bytes = try JSONEncoder().encode(Record(count: 8))
        try bytes.write(to: target)
        let link = directory.appendingPathComponent(file.name)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let store = PersistenceStore(directory: directory)
        guard case .unreadable = store.load(file) else { return XCTFail("Symlink must not load") }
        XCTAssertThrowsError(try store.save(Record(count: 1), to: file))
        XCTAssertThrowsError(try store.remove(file))
        XCTAssertThrowsError(try PersistenceStore(directory: directory).save(Record(count: 1), to: file))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
    }

    func testSymlinkProfileDirectoryIsRejected() throws {
        let base = directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let target = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("profile")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let store = PersistenceStore(directory: link)
        guard case .unreadable = store.load(file) else { return XCTFail("Symlink directory must not load") }
        XCTAssertThrowsError(try store.save(Record(count: 1), to: file))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testNonRegularFilesAndUnsafeNamesAreRejected() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(file.name), withIntermediateDirectories: true)
        let store = PersistenceStore(directory: directory)
        guard case .unreadable = store.load(file) else { return XCTFail("Directory must not load") }
        XCTAssertThrowsError(try store.save(Record(count: 1), to: file))
        let unsafe = PersistenceFile<Record>(name: "../outside.json")
        guard case .unreadable = store.load(unsafe) else { return XCTFail("Traversal must not load") }
        XCTAssertThrowsError(try store.save(Record(count: 1), to: unsafe))
    }

    func testRemoveMissingOrLoadedFileAndSaveAgain() throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(directory: directory)
        try store.remove(file)
        try store.save(Record(count: 1), to: file)
        try store.remove(file)
        guard case .missing = store.load(file) else { return XCTFail("Expected removed state") }
        XCTAssertTrue(try store.save(Record(count: 1), to: file))
    }

    func testPreferenceWrapperRetainsExistingKeysAndValues() throws {
        let name = "TokenBarPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = PreferenceStore(defaults)
        preferences.set(["one", "two"], forKey: "menuQuotaSelection.v1")
        preferences.set("hour", forKey: "trendRange.v1")
        preferences.set(30.0, forKey: "refreshSeconds")
        preferences.set(false, forKey: "showsAgentPrefix.v1")
        preferences.set(Data([1, 2]), forKey: "fixture.data")
        XCTAssertEqual(preferences.stringArray(forKey: "menuQuotaSelection.v1"), ["one", "two"])
        XCTAssertEqual(preferences.string(forKey: "trendRange.v1"), "hour")
        XCTAssertEqual(preferences.double(forKey: "refreshSeconds"), 30)
        XCTAssertFalse(preferences.bool(forKey: "showsAgentPrefix.v1"))
        XCTAssertEqual(preferences.data(forKey: "fixture.data"), Data([1, 2]))
        XCTAssertEqual(defaults.string(forKey: "trendRange.v1"), "hour")
        preferences.removeObject(forKey: "trendRange.v1")
        XCTAssertNil(preferences.object(forKey: "trendRange.v1"))
    }
}

private struct ReadingCacheFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBarReadingCache-\(UUID().uuidString)")
    let suite = "TokenBarReadingCacheTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let account = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: "/tmp/synthetic-quota.json")
    let reading = AccountReading(status: .stale, checkedAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastSuccessAt: Date(timeIntervalSince1970: 1_700_000_000),
        windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 37)])
    var cacheURL: URL { root.appendingPathComponent(ReadingCache.file.name) }

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let cache = ReadingCache(sourceSignature: AccountEmail.sourceSignature(account), reading: reading)
        try PersistenceStore(directory: root).save([account.id.uuidString: cache], to: ReadingCache.file)
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private final class RecordingFileOperations: PersistenceFileOperations {
    enum Operation { case fileSync, rename, directorySync }
    var events: [Operation] = []
    var failure: Operation?
    var beforeOperation: ((Operation) throws -> Void)?
    private let local = LocalPersistenceFileOperations()

    private func record(_ operation: Operation) throws {
        events.append(operation)
        try beforeOperation?(operation)
        if failure == operation { throw PersistenceError.unavailable }
    }

    func synchronize(_ descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw PersistenceError.unavailable }
        try record((info.st_mode & S_IFMT) == S_IFDIR ? .directorySync : .fileSync)
        try local.synchronize(descriptor)
    }

    func rename(_ temporary: String, to name: String, in directoryFD: Int32) throws {
        try record(.rename)
        try local.rename(temporary, to: name, in: directoryFD)
    }
}
