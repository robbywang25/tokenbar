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
