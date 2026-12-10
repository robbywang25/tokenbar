import Foundation
import XCTest
@testable import TokenBar

final class ReadingCacheEncodingTests: XCTestCase {
    func testCacheBoundsOptionalTrendWithoutLosingReadingsOrBlockingSaves() throws {
        for pointCount in [512, 513] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var expected = cache()
            let key = try XCTUnwrap(expected.first(where: { $0.value.reading != nil })?.key)
            let point = try XCTUnwrap(expected[key]?.reading?.windows[0].usageTrend?.balancePoints.first)
            expected[key]?.reading?.windows[0].usageTrend?.balancePoints = (0..<pointCount).map { index in
                QuotaBalancePoint(at: point.at.addingTimeInterval(Double(index - pointCount + 1)),
                    remaining: point.remaining, connect: index > 0)
            }
            struct Envelope: Encodable { let schemaVersion = 1; let value: [String: ReadingCache] }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(Envelope(value: expected)).write(to: root.appendingPathComponent(ReadingCache.file.name))
            if pointCount > 512 { expected[key]?.reading?.windows[0].usageTrend = nil }
            let store = PersistenceStore(directory: root)
            guard case .loaded(var restored) = store.load(ReadingCache.file) else {
                return XCTFail("Optional history must not quarantine valid cached balances")
            }
            XCTAssertEqual(restored, expected, "Keep every account and quota field at \(pointCount) points")
            if pointCount > 512 { XCTAssertNil(restored[key]?.reading?.windows[0].usageTrend) }
            else { XCTAssertEqual(restored[key]?.reading?.windows[0].usageTrend?.balancePoints.count, 512) }
            restored[key]?.reading?.credits = 12
            XCTAssertTrue(try store.save(restored, to: ReadingCache.file))
            guard case .loaded(let saved) = PersistenceStore(directory: root).load(ReadingCache.file) else {
                return XCTFail("A discarded optional trend must not block subsequent persistence")
            }
            XCTAssertEqual(saved, restored)
        }
    }

    func testMalformedOptionalTrendDoesNotRejectQuotaWindow() throws {
        let window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 42, remaining: 21,
            limit: 50, unit: "requests", resetsAt: Date(timeIntervalSince1970: 1_793_145_600),
            startsAt: Date(timeIntervalSince1970: 1_793_142_000), group: "additional", model: "test", unlimited: true)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(window)) as? [String: Any])
        for invalid: Any in ["broken", ["balancePoints": "broken"], NSNull()] {
            object["usageTrend"] = invalid
            let restored = try JSONDecoder().decode(QuotaWindow.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(restored, window)
        }
        object.removeValue(forKey: "usageTrend")
        XCTAssertEqual(try JSONDecoder().decode(QuotaWindow.self, from: JSONSerialization.data(withJSONObject: object)), window)
        object["remainingPercent"] = "broken"
        XCTAssertThrowsError(try JSONDecoder().decode(QuotaWindow.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    private func cache() -> [String: ReadingCache] {
        let now = Date(timeIntervalSince1970: 1_793_145_600)
        let trend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3_600), to: now,
            bucketSeconds: 300, balancePoints: [QuotaBalancePoint(at: now, remaining: 50, connect: false)], coverageSeconds: 300)
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 50, usageTrend: trend),
                      QuotaWindow(id: "day", label: "每日", remainingPercent: 70)],
            detail: "引号 \\\"windows\\\":[] / \\ \n 中文", resetHistoryIdentity: "epoch")
        let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/tmp/synthetic.json")
        let signature = AccountEmail.sourceSignature(account)
        return [account.id.uuidString: ReadingCache(sourceSignature: signature, reading: reading,
                    menu: MenuReadingCache(account: account, reading: reading),
                    email: RememberedAccountEmail(email: "synthetic@example.invalid", sourceSignature: signature, identityKey: nil)),
                UUID().uuidString: ReadingCache(sourceSignature: "empty")]
    }

    func testChangingBalancesAndObservationTimesDoesNotReencodeStableTrends() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(directory: root)
        var values = cache()
        let key = try XCTUnwrap(values.first(where: { $0.value.reading != nil })?.key)
        try store.save(values, to: ReadingCache.file)
        for tick in 1...3 {
            values[key]?.reading?.checkedAt.addTimeInterval(10)
            values[key]?.reading?.credits = Double(tick)
            values[key]?.reading?.windows[0].remainingPercent = Double(tick)
            XCTAssertTrue(try store.save(values, to: ReadingCache.file))
        }
        XCTAssertEqual(store.trendEncodeCount, 1)
        guard case .loaded(let restored) = PersistenceStore(directory: root).load(ReadingCache.file) else {
            return XCTFail("Expected unchanged legacy schema")
        }
        XCTAssertEqual(restored, values)
        let persisted = try Data(contentsOf: root.appendingPathComponent(ReadingCache.file.name))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        struct Envelope: Encodable { let schemaVersion = 1; let value: [String: ReadingCache] }
        XCTAssertEqual(persisted, try encoder.encode(Envelope(value: values)))
        let object = try JSONSerialization.jsonObject(with: persisted) as! [String: Any]
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [ReadingCache.file.name])
    }

    func testChangedRemovedAndReorderedTrendsAreWrittenAndRestoredExactly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(directory: root)
        var values = cache()
        let key = try XCTUnwrap(values.first(where: { $0.value.reading != nil })?.key)
        try store.save(values, to: ReadingCache.file)
        values[key]?.reading?.windows[0].usageTrend?.balancePoints[0].remaining = 49
        XCTAssertTrue(try store.save(values, to: ReadingCache.file))
        XCTAssertEqual(store.trendEncodeCount, 2)
        values[key]?.reading?.windows.reverse()
        XCTAssertTrue(try store.save(values, to: ReadingCache.file))
        guard case .loaded(let reordered) = store.load(ReadingCache.file) else { return XCTFail("Expected cache") }
        XCTAssertEqual(reordered, values)
        values[key]?.reading?.windows[1].usageTrend = nil
        XCTAssertTrue(try store.save(values, to: ReadingCache.file))
        guard case .loaded(let removed) = store.load(ReadingCache.file) else { return XCTFail("Expected cache") }
        XCTAssertEqual(removed, values)
    }

    func testExistingSortedJSONFileLoadsAndMigratesWithoutLosingFields() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = cache()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        struct Envelope: Encodable { let schemaVersion = 1; let value: [String: ReadingCache] }
        try encoder.encode(Envelope(value: values)).write(to: root.appendingPathComponent(ReadingCache.file.name))
        let store = PersistenceStore(directory: root)
        guard case .loaded(let original) = store.load(ReadingCache.file) else { return XCTFail("Expected old format") }
        XCTAssertEqual(original, values)
        XCTAssertFalse(try store.save(original, to: ReadingCache.file))
        let key = try XCTUnwrap(values.first(where: { $0.value.reading != nil })?.key)
        values[key]?.reading?.checkedAt.addTimeInterval(10)
        XCTAssertTrue(try store.save(values, to: ReadingCache.file))
        guard case .loaded(let restored) = PersistenceStore(directory: root).load(ReadingCache.file) else { return XCTFail("Expected new format") }
        XCTAssertEqual(restored, values)
    }
}
