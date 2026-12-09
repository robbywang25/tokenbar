import Foundation
import XCTest
@testable import TokenBar

final class IORefreshTests: XCTestCase {
    func testMenuCacheEncodesTrendOnlyInLiveReadingAndStillReadsOldMenuCopy() throws {
        let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/tmp/synthetic.json")
        let now = Date()
        let trend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3_600), to: now,
            bucketSeconds: 300, balancePoints: [QuotaBalancePoint(at: now, remaining: 50, connect: false)], coverageSeconds: 300)
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 50, usageTrend: trend)])
        let menu = MenuReadingCache(account: account, reading: reading)
        let record = ReadingCache(sourceSignature: menu.sourceSignature, reading: reading, menu: menu)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = PersistenceStore(directory: directory)
        XCTAssertTrue(try persistence.save([account.id.uuidString: record], to: ReadingCache.file))
        XCTAssertFalse(try persistence.save([account.id.uuidString: record], to: ReadingCache.file))
        XCTAssertEqual(persistence.writeCounts["reading-cache.json"], 1)
        let text = String(decoding: try Data(contentsOf: directory.appendingPathComponent("reading-cache.json")), as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "balancePoints").count - 1, 1)
        let legacy = try JSONSerialization.data(withJSONObject: ["sourceSignature": menu.sourceSignature,
            "reading": JSONSerialization.jsonObject(with: JSONEncoder().encode(reading))])
        let restored = try JSONDecoder().decode(MenuReadingCache.self, from: legacy)
        XCTAssertEqual(restored.reading.windows.first?.usageTrend, trend)
        XCTAssertTrue(restored.matches(account, current: reading))
        let rewritten = String(decoding: try JSONEncoder().encode(restored), as: UTF8.self)
        XCTAssertFalse(rewritten.contains("balancePoints"))
    }

    @MainActor
    func testCorruptAccountEntryKeepsValidSiblingsAndProtectsOriginalFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "IORefreshTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let accounts = ["one", "two"].map { AccountConfig(provider: .codex, name: $0, method: .localFile, location: "/tmp/" + $0) }
        let valid = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(accounts)) as? [Any])
        let bytes = try JSONSerialization.data(withJSONObject: [valid[0], ["provider": "unknown"], valid[1]])
        let url = root.appendingPathComponent("accounts.json")
        try bytes.write(to: url)
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        defer { store.stop() }
        XCTAssertEqual(store.accounts, accounts)
        XCTAssertTrue(store.accountsReadFailed)
        XCTAssertThrowsError(try store.storePersistence.save(accounts, name: "accounts.json"))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testZeroCodexResetCardsSkipDetailRequestsButPositiveAndStaleDetailFetch() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"tokens":{"access_token":"synthetic-access"}}"#.utf8).write(to: file)
        let server = CardRequestProbe()
        let client = ProviderClient(credentialKeychain: OAuthFakeKeychain(), httpReader: { try await server.read($0) })
        let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: file.path)
        let first = try await client.fetch(account)
        _ = try await client.fetch(account)
        let zeroCount = await server.details
        XCTAssertEqual(zeroCount, 0)
        await server.setAvailable(1)
        _ = try await client.fetch(account)
        let positiveCount = await server.details
        XCTAssertEqual(positiveCount, 1)
        await server.setAvailable(0)
        _ = try await client.fetch(account)
        let freshCount = await server.details
        XCTAssertEqual(freshCount, 1)
        await client.codexCardDetails.record(try XCTUnwrap(first.identityKey), at: Date().addingTimeInterval(-301))
        _ = try await client.fetch(account)
        let staleCount = await server.details
        XCTAssertEqual(staleCount, 2)
    }

    func testClaudeUserAgentUsesBundleVersionOrNeutralFallback() async throws {
        let data = Data(#"{"claudeAiOauth":{"accessToken":"synthetic-access"}}"#.utf8)
        let client = ProviderClient(credentialReader: { _, _ in data }, credentialKeychain: OAuthFakeKeychain(), httpReader: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "TokenBar/" + ProviderClient.appVersion())
            XCTAssertFalse(request.value(forHTTPHeaderField: "User-Agent")?.contains("0.6.0") ?? true)
            return Data(#"{"five_hour":{"utilization":12}}"#.utf8)
        })
        _ = try await client.fetch(AccountConfig(provider: .claude, name: "Fixture", method: .keychain, location: "synthetic-" + UUID().uuidString))
        XCTAssertEqual(ProviderClient.appVersion(bundle: Bundle(for: Self.self)), "0")
    }
}

private actor CardRequestProbe {
    var details = 0
    private var available = 0
    func setAvailable(_ value: Int) { available = value }
    func read(_ request: URLRequest) throws -> Data {
        if request.url?.path.hasSuffix("rate-limit-reset-credits") == true {
            details += 1
            return Data(#"{"available_count":0,"credits":[]}"#.utf8)
        }
        return try JSONSerialization.data(withJSONObject: ["rate_limit": ["primary_window": ["used_percent": 12]],
            "rate_limit_reset_credits": ["available_count": available]])
    }
}
