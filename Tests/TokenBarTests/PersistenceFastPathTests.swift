import Darwin
import Foundation
import XCTest
@testable import TokenBar

final class PersistenceFastPathTests: XCTestCase {
    private struct Counted: Codable, Equatable {
        var count: Int
        static var encodes = 0
        private enum CodingKeys: CodingKey { case count }
        func encode(to encoder: Encoder) throws {
            Self.encodes += 1
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(count, forKey: .count)
        }
    }

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TokenBarFastPath-" + UUID().uuidString)
    }

    func testUnchangedValueSkipsEncodingAndWritesButValidatesEverySave() throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(directory: root)
        var validations = 0
        let file = PersistenceFile<Counted>(name: "counted.json", validate: { _ in validations += 1 })
        Counted.encodes = 0
        XCTAssertTrue(try store.save(Counted(count: 1), to: file))
        XCTAssertFalse(try store.save(Counted(count: 1), to: file))
        XCTAssertEqual(Counted.encodes, 1)
        XCTAssertEqual(store.writeCounts[file.name], 1)
        XCTAssertEqual(validations, 2)
        XCTAssertTrue(try store.save(Counted(count: 2), to: file))
        XCTAssertEqual(Counted.encodes, 2)
    }

    func testUnchangedValueRepairsMissingOrChangedLiveDestinationWithoutEncoding() throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(directory: root)
        let file = PersistenceFile<Counted>(name: "counted.json")
        let url = root.appendingPathComponent(file.name)
        Counted.encodes = 0
        try store.save(Counted(count: 1), to: file)
        let original = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(try store.save(Counted(count: 1), to: file))
        try Data("{\"count\":2}".utf8).write(to: url)
        XCTAssertTrue(try store.save(Counted(count: 1), to: file))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(Counted.encodes, 1)
    }

    func testUnchangedValueStillQuarantinesSymlinksDirectoriesAndFIFOs() throws {
        for kind in 0..<3 {
            let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
            let store = PersistenceStore(directory: root)
            let file = PersistenceFile<Counted>(name: "counted.json")
            let url = root.appendingPathComponent(file.name)
            try store.save(Counted(count: 1), to: file)
            try FileManager.default.removeItem(at: url)
            switch kind {
            case 0:
                let target = root.appendingPathComponent("target.json")
                try Data("private".utf8).write(to: target)
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            case 1: try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            default: XCTAssertEqual(mkfifo(url.path, 0o600), 0)
            }
            XCTAssertThrowsError(try store.save(Counted(count: 1), to: file))
            try FileManager.default.removeItem(at: url)
            XCTAssertThrowsError(try store.save(Counted(count: 1), to: file))
        }
    }

    func testMutableEquatableReferenceIsReencodedAfterMutation() throws {
        final class Mutable: Codable, Equatable {
            var count = 1
            static func == (lhs: Mutable, rhs: Mutable) -> Bool { lhs.count == rhs.count }
        }
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(directory: root)
        let file = PersistenceFile<Mutable>(name: "reference.json")
        let value = Mutable()
        try store.save(value, to: file)
        value.count = 2
        XCTAssertTrue(try store.save(value, to: file))
        guard case .loaded(let restored) = store.load(file) else { return XCTFail("Expected changed reference") }
        XCTAssertEqual(restored.count, 2)
    }

    func testSemanticCacheRespectsSchemaSizeValidationAndRemoval() throws {
        let root = directory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(directory: root)
        let plain = PersistenceFile<Counted>(name: "counted.json")
        try store.save(Counted(count: 1), to: plain)
        XCTAssertThrowsError(try store.save(Counted(count: 1), to: PersistenceFile<Counted>(name: plain.name, maximumBytes: 1)))
        XCTAssertThrowsError(try store.save(Counted(count: 1), to: PersistenceFile<Counted>(name: plain.name, validate: { _ in throw PersistenceError.invalidFile })))
        let versioned = PersistenceFile<Counted>(name: plain.name, schemaVersion: 2)
        XCTAssertTrue(try store.save(Counted(count: 1), to: versioned))
        guard case .loaded(let value) = store.load(versioned) else { return XCTFail("Expected new schema") }
        XCTAssertEqual(value.count, 1)
        try store.remove(versioned)
        XCTAssertTrue(try store.save(Counted(count: 1), to: plain))
        guard case .loaded = store.load(plain) else { return XCTFail("Expected unwrapped file") }
    }
}
