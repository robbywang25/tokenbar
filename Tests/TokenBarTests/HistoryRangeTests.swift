import Foundation
import XCTest
@testable import TokenBar

final class HistoryRangeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)
    private let epoch = "12345678-1234-1234-1234-123456789abc"
    private func stamp(_ offset: TimeInterval = 0) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)) }
    private func document(_ range: QuotaHistoryRange, epoch: String? = nil, advertises: Bool = true) -> [String: Any] {
        let trend: [String: Any] = ["status": "ready", "metric": "quota", "unit": "percentage-points", "from": stamp(-range.duration), "to": stamp(),
            "bucketSeconds": range == .hour ? 300 : range == .day ? 3600 : 21600,
            "balancePoints": [["at": stamp(-120), "remaining": 80, "connect": false], ["at": stamp(), "remaining": 75, "connect": true]],
            "totalUsed": 5, "coverageSeconds": 120, "observedAt": stamp()]
        return ["schemaVersion": 1, "historyRange": range.rawValue, "historyRanges": advertises ? ["1h", "24h", "7d"] : ["1h"], "collectedAt": stamp(),
            "accounts": [["id": "codex-one", "product": "codex", "status": "connected", "checkedAt": stamp(), "lastSuccessAt": stamp(),
                "resetHistoryIdentity": epoch ?? self.epoch, "profile": ["email": "fixture@example.test"],
                "windows": [["id": "weekly", "label": "每周", "unit": "percent", "remainingPercent": 75, "usageTrend": trend]]]]]
    }
    private func write(_ object: Any, to file: URL) throws { try JSONSerialization.data(withJSONObject: object).write(to: file, options: .atomic) }

    func testHourReadingSkipsHistoryCatalogPreparation() async throws {
        let root = document(.hour, advertises: false)
        let config = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile,
            location: "/unused/snapshot.json", sourceAccountID: "codex-one")
        let reading = try ProviderClient.parseSnapshot(object: root, sourceAccountID: config.sourceAccountID, at: now)
        let provider = SnapshotProvider(client: ProviderClient(now: { self.now }))
        for range in [QuotaHistoryRange.hour, .day, .week] {
            var preparations = 0
            func catalog() -> SnapshotCatalog {
                preparations += 1
                return SnapshotCatalog(entries: [.init(id: config.sourceAccountID, serviceLabel: config.displayService, reading: reading)])
            }
            let result = try await provider.rangedReading(reading, catalog: catalog(),
                config: config, root: root, source: "snapshot", range: range)
            XCTAssertEqual(result, reading, range.rawValue)
            XCTAssertEqual(preparations, range == .hour ? 0 : 1,
                "Hourly reads must skip the account lookup and history catalog construction")
        }
    }

    func testDefaultHourFetchPreservesSelectedReadingInLargeSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("snapshot.json")
        var root = document(.hour)
        let selected = try XCTUnwrap((root["accounts"] as? [[String: Any]])?.first)
        // Unselected rows deliberately lack valid readings; only the selected account is parsed.
        root["accounts"] = (0..<999).map { ["id": "unselected-\($0)"] as [String: Any] } + [selected]
        try write(root, to: file)
        try write(document(.day), to: directory.appendingPathComponent("snapshot.json.range-24h.json"))
        let client = ProviderClient(now: { self.now })
        for sourceID in ["codex-one", ""] {
            if sourceID.isEmpty {
                root["accounts"] = [selected]
                try write(root, to: file)
            }
            let config = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile,
                location: file.path, sourceAccountID: sourceID)
            let expected = try ProviderClient.parseSnapshot(object: root, sourceAccountID: sourceID,
                source: SnapshotSource.locationKey(config), at: now)
            let result = try await client.fetch(config)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(result.windows.first?.usageTrend?.range, .hour)
        }
    }

    func testAdvertisedFixedSiblingProvidesOnlyMatchingWindowHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let primary = root.appendingPathComponent("snapshot.json"), sibling = root.appendingPathComponent("snapshot.json.range-24h.json")
        try write(document(.hour), to: primary); try write(document(.day), to: sibling)
        let config = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: primary.path)
        let client = ProviderClient(now: { self.now })
        let result = try await client.fetchCatalog(config, range: .day)
        let r = try XCTUnwrap(result.entries.first?.reading)
        XCTAssertEqual(r.windows.first?.usageTrend?.range, .day)
        XCTAssertEqual(r.windows.first?.remainingPercent, 75)
        XCTAssertEqual(r.lastSuccessAt, now)
        XCTAssertEqual(r.sourceCollectedAt, now)
        try write(document(.day, epoch: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"), to: sibling)
        let mismatched = try await client.fetchCatalog(config, range: .day)
        XCTAssertNotEqual(mismatched.entries.first?.reading.windows.first?.usageTrend?.range, .day)
        try write(document(.week), to: sibling)
        let wrongRange = try await client.fetchCatalog(config, range: .day)
        XCTAssertNotEqual(wrongRange.entries.first?.reading.windows.first?.usageTrend?.range, .day)
    }

    func testLegacyUnadvertisedMissingAndSymlinkedHistoryCannotExpandSourceReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let primary = root.appendingPathComponent("snapshot.json"), sibling = root.appendingPathComponent("snapshot.json.range-7d.json"), target = root.appendingPathComponent("unrelated.json")
        let config = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile, location: primary.path)
        let client = ProviderClient(now: { self.now })
        try write(document(.hour, advertises: false), to: primary); try write(document(.week), to: sibling)
        var result = try await client.fetchCatalog(config, range: .week)
        XCTAssertEqual(result.entries[0].reading.windows[0].usageTrend?.range, .hour)
        try write(document(.hour), to: primary); try FileManager.default.removeItem(at: sibling)
        result = try await client.fetchCatalog(config, range: .week)
        XCTAssertEqual(result.entries[0].reading.windows[0].remainingPercent, 75)
        XCTAssertNotEqual(result.entries[0].reading.windows[0].usageTrend?.range, .week)
        try write(document(.week), to: target); try FileManager.default.createSymbolicLink(at: sibling, withDestinationURL: target)
        result = try await client.fetchCatalog(config, range: .week)
        XCTAssertNotEqual(result.entries[0].reading.windows[0].usageTrend?.range, .week)
    }

    func testRangeMergeRejectsChangedQuotaDefinitionOrDifferentObservation() throws {
        let base = try SnapshotCatalog.parse(JSONSerialization.data(withJSONObject: document(.hour)), source: "fixture", at: now)
        let original = try SnapshotCatalog.parse(JSONSerialization.data(withJSONObject: document(.day)), source: "fixture", at: now)
        for mutation in 0...5 {
            var other = original
            switch mutation {
            case 0: other.entries[0].reading.windows[0].group = "additional"
            case 1: other.entries[0].reading.windows[0].resetsAt = now
            case 2: other.entries[0].reading.windows[0].remainingPercent = 74
            case 3: other.entries[0].reading.lastSuccessAt = now.addingTimeInterval(1)
            case 4: other.entries[0].reading.product = "another"
            default: other.entries[0].reading.email = "other@example.test"
            }
            let result = base.mergingHistory(other, range: .day)
            XCTAssertEqual(result.entries[0].reading.windows[0].usageTrend?.range, .hour)
            XCTAssertEqual(result.entries[0].reading.windows[0].remainingPercent, 75)
        }
    }

    private func syntheticCatalog(accounts: Int, windows: Int, range: QuotaHistoryRange) -> SnapshotCatalog {
        SnapshotCatalog(entries: (0..<accounts).map { account in
            let quotas = (0..<windows).map { index in
                QuotaWindow(id: "window-\(index)", label: "窗口 \(index)", remainingPercent: 75,
                    resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-3600),
                    usageTrend: QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-range.duration),
                        to: now, bucketSeconds: range == .hour ? 300 : 3600, balancePoints: [],
                        totalUsed: Double(account * windows + index), coverageSeconds: 120, observedAt: now))
            }
            var reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                windows: quotas, credits: Double(account), email: "account-\(account)@example.test")
            reading.resetHistoryIdentity = epoch
            reading.product = "codex"
            reading.sourceCollectedAt = now
            return SnapshotCatalog.Entry(id: "account-\(account)", serviceLabel: "合成账号", reading: reading)
        })
    }

    func testLargeRangeMergeKeepsAccountAndExactWindowBoundaries() {
        let base = syntheticCatalog(accounts: 16, windows: 64, range: .hour)
        var history = syntheticCatalog(accounts: 16, windows: 64, range: .day)
        var expected = base
        for account in history.entries.indices {
            switch account % 8 {
            case 1: history.entries[account].reading.resetHistoryIdentity = "different-epoch"
            case 2: history.entries[account].reading.product = "another-product"
            case 3: history.entries[account].reading.email = "another@example.test"
            case 4: history.entries[account].reading.lastSuccessAt = now.addingTimeInterval(1)
            case 5: history.entries[account].id = "unrelated-\(account)"
            case 6: history.entries[account].reading.resetHistoryIdentity = nil
            default: break
            }
            for index in history.entries[account].reading.windows.indices {
                switch index % 12 {
                case 1: history.entries[account].reading.windows[index].id = "missing-\(index)"
                case 2: history.entries[account].reading.windows[index].group = "additional"
                case 3: history.entries[account].reading.windows[index].model = "other-model"
                case 4: history.entries[account].reading.windows[index].unit = "requests"
                case 5: history.entries[account].reading.windows[index].label = "另一窗口"
                case 6: history.entries[account].reading.windows[index].startsAt = now
                case 7: history.entries[account].reading.windows[index].resetsAt = now
                case 8: history.entries[account].reading.windows[index].remainingPercent = 74
                case 9: history.entries[account].reading.windows[index].unlimited = true
                case 10: history.entries[account].reading.windows[index].usageTrend?.from = now.addingTimeInterval(-3600)
                case 11: history.entries[account].reading.windows[index].usageTrend = nil
                default:
                    if account % 8 == 0 || account % 8 == 7 {
                        expected.entries[account].reading.windows[index].usageTrend = history.entries[account].reading.windows[index].usageTrend
                    }
                }
            }
            history.entries[account].reading.windows.reverse()
        }
        history.entries.reverse()
        let merged = base.mergingHistory(history, range: .day)
        XCTAssertEqual(merged.entries.map(\.id), base.entries.map(\.id))
        XCTAssertEqual(merged.entries.map(\.reading), expected.entries.map(\.reading),
            "Only histories with the same account observation and exact window definition may replace base trends")
    }

    func testRangeMergeKeepsFirstDuplicateWindowEvenWhenItCannotMerge() {
        let base = syntheticCatalog(accounts: 1, windows: 2, range: .hour)
        var history = syntheticCatalog(accounts: 1, windows: 2, range: .day)
        let first = history.entries[0].reading.windows[0]
        var duplicate = first
        duplicate.usageTrend?.totalUsed = 999
        history.entries[0].reading.windows.insert(duplicate, at: 1)
        XCTAssertEqual(base.mergingHistory(history, range: .day).entries[0].reading.windows[0].usageTrend, first.usageTrend)
        history.entries[0].reading.windows[0].label = "不匹配"
        let merged = base.mergingHistory(history, range: .day)
        XCTAssertEqual(merged.entries[0].reading.windows[0], base.entries[0].reading.windows[0],
            "An incompatible first duplicate must not fall through to a later matching duplicate")
        XCTAssertEqual(merged.entries[0].reading.windows[1], history.entries[0].reading.windows[2])
    }

    func testRangeMergeWindowLookupScaling() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKENBAR_HISTORY_PERF"] == "1",
            "Opt-in history lookup scaling regression")
        // Missing IDs force the old first(where:) lookup to inspect every candidate.
        // Normalize by window count so the assertion measures lookup scaling rather than machine speed.
        func fixture(_ count: Int) -> (SnapshotCatalog, SnapshotCatalog) {
            let base = syntheticCatalog(accounts: 1000, windows: count, range: .hour)
            var other = syntheticCatalog(accounts: 1000, windows: count, range: .day)
            for account in other.entries.indices {
                for index in other.entries[account].reading.windows.indices {
                    other.entries[account].reading.windows[index].id = "absent-\(index)"
                }
            }
            return (base, other)
        }
        let small = fixture(8), large = fixture(64)
        func elapsed(_ fixture: (SnapshotCatalog, SnapshotCatalog)) -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            let result = fixture.0.mergingHistory(fixture.1, range: .day)
            let duration = ProcessInfo.processInfo.systemUptime - start
            XCTAssertEqual(result.entries.count, 1000)
            XCTAssertEqual(result.entries[999].reading.windows.last?.usageTrend?.range, .hour)
            return duration
        }
        _ = elapsed(small); _ = elapsed(large)
        var smallSamples: [Double] = [], largeSamples: [Double] = []
        for _ in 0..<7 {
            smallSamples.append(elapsed(small))
            largeSamples.append(elapsed(large))
        }
        let smallMedian = smallSamples.sorted()[3], largeMedian = largeSamples.sorted()[3]
        let perWindowRatio = largeMedian / smallMedian / 8
        print("HISTORY_PERF accounts=1000 smallWindows=8 largeWindows=64 samples=7 smallMedianMs=\(smallMedian * 1000) largeMedianMs=\(largeMedian * 1000) perWindowRatio=\(perWindowRatio)")
        XCTAssertLessThan(perWindowRatio, 3,
            "Increasing candidate windows eightfold must not make each lookup scale linearly")
    }

    @MainActor
    func testSingleAccountSnapshotLoadsRangesWithoutBecomingADiscoverySubscription() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "HistoryRangeTests." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let primary = root.appendingPathComponent("snapshot.json")
        var base = document(.hour), history = document(.day)
        for key in ["primary", "history"] {
            var object = key == "primary" ? base : history
            var rows = object["accounts"] as! [[String: Any]]
            var sibling = rows[0]; sibling["id"] = "another-account"; rows.append(sibling); object["accounts"] = rows
            if key == "primary" { base = object } else { history = object }
        }
        try write(base, to: primary); try write(history, to: root.appendingPathComponent("snapshot.json.range-24h.json"))
        let config = AccountConfig(provider: .snapshot, name: "Only selected", method: .snapshotFile,
                                   location: primary.path, sourceAccountID: "codex-one")
        let client = ProviderClient(now: { self.now })
        let reading = try await client.fetch(config, range: .day)
        XCTAssertEqual(reading.windows.first?.usageTrend?.range, .day)
        let store = AppStore(directory: root.appendingPathComponent("app"), client: client, startTimers: false, defaults: defaults)
        store.accounts = [config]
        store.setTrendRange(.day)
        for _ in 0..<100 where store.readings[config.id]?.windows.first?.usageTrend?.range != .day {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(store.readings[config.id]?.windows.first?.usageTrend?.range, .day)
        XCTAssertEqual(store.accounts.map(\.id), [config.id]); XCTAssertTrue(store.snapshotSources.isEmpty)
    }

    @MainActor
    func testRangeChangesNeverReadDirectProviderCredentialsOrReplaceTheirReadings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "HistoryRangeTests." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let primary = root.appendingPathComponent("snapshot.json")
        try write(document(.hour), to: primary)
        try write(document(.day), to: root.appendingPathComponent("snapshot.json.range-24h.json"))
        try write(document(.week), to: root.appendingPathComponent("snapshot.json.range-7d.json"))
        let calls = HistoryProviderCalls()
        let client = ProviderClient(now: { self.now }, credentialReader: { _, _ in calls.record(); throw ProviderError.needsAuth }, credentialKeychain: OAuthFakeKeychain())
        let direct = AccountConfig(provider: .codex, name: "Independent direct", method: .keychain, location: "synthetic-keychain")
        let snapshot = AccountConfig(provider: .snapshot, name: "History", method: .snapshotFile, location: primary.path, sourceAccountID: "codex-one")
        let stored = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                                    windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 42)])
        let store = AppStore(directory: root.appendingPathComponent("app"), client: client, startTimers: false, defaults: defaults)
        store.accounts = [direct, snapshot]; store.readings[direct.id] = stored
        for range in [QuotaHistoryRange.day, .week, .hour] {
            store.setTrendRange(range)
            for _ in 0..<100 where store.readings[snapshot.id]?.windows.first?.usageTrend?.range != range {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(store.readings[snapshot.id]?.windows.first?.usageTrend?.range, range)
            XCTAssertEqual(store.readings[direct.id], stored)
        }
        XCTAssertEqual(calls.count, 0)
    }

    @MainActor
    func testRapidRangeRoundTripSchedulesLatestRefreshAndPersistsOnlyLocalPreference() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "HistoryRangeTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        var calls = 0
        store.beforeRefresh = { calls += 1; if calls == 1 { try? await Task.sleep(nanoseconds: 80_000_000) } }
        let task = Task { await store.refreshScheduler.refresh() }
        while !store.isRefreshing { await Task.yield() }
        store.setTrendRange(.day); store.setTrendRange(.hour)
        await task.value
        for _ in 0..<50 where calls < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertGreaterThanOrEqual(calls, 2)
        XCTAssertEqual(store.trendRange, .hour)
        XCTAssertEqual(AppStore(directory: root, startTimers: false, defaults: defaults).trendRange, .hour)
        XCTAssertFalse(try store.storeCloudSync.exportCloudRecords().keys.contains { $0.contains("trendRange") })
    }
}

private final class HistoryProviderCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func record() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
