import Foundation
import XCTest
@testable import TokenBar

final class TokenBarMCPTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-mcp-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func parseJSON(_ text: String?) throws -> [String: Any] {
        let raw = try XCTUnwrap(text)
        let data = try XCTUnwrap(raw.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testInitializeAndToolsList() throws {
        let now = Date(timeIntervalSince1970: 1_798_500_000)
        let store = TokenBarMCPConnectionStore(directory: tempDir)
        let created = try store.createConnection(clientName: "Codex Test", now: now)
        let server = TokenBarMCPServer(
            connectionStore: store,
            provider: SyntheticTokenBarMCPDataProvider(),
            defaultToken: created.rawToken
        )

        let initObj = try parseJSON(server.handleLine(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            now: now
        ))
        let initResult = try XCTUnwrap(initObj["result"] as? [String: Any])
        let serverInfo = try XCTUnwrap(initResult["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, "tokenbar-mcp")
        XCTAssertEqual(serverInfo["version"] as? String, "1.0.0")

        let listObj = try parseJSON(server.handleLine(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#,
            now: now
        ))
        let listResult = try XCTUnwrap(listObj["result"] as? [String: Any])
        let tools = try XCTUnwrap(listResult["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, [
            "tokenbar_get_status",
            "tokenbar_list_quotas",
            "tokenbar_get_account_quota",
            "tokenbar_get_quota_history",
            "tokenbar_list_sources"
        ])
        for tool in tools {
            let annotations = try XCTUnwrap(tool["annotations"] as? [String: Any])
            XCTAssertEqual(annotations["readOnlyHint"] as? Bool, true)
            XCTAssertEqual(annotations["destructiveHint"] as? Bool, false)
        }
    }

    func testSyntheticTwoSourceFreshVsStaleAndZeroLeakage() throws {
        let now = Date(timeIntervalSince1970: 1_798_500_000)
        let store = TokenBarMCPConnectionStore(directory: tempDir)
        let created = try store.createConnection(clientName: "Claude Code", now: now)
        let server = TokenBarMCPServer(
            connectionStore: store,
            provider: SyntheticTokenBarMCPDataProvider(),
            defaultToken: created.rawToken
        )

        let quotasRaw = try XCTUnwrap(server.handleLine(
            #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"tokenbar_list_quotas","arguments":{}}}"#,
            now: now
        ))
        XCTAssertTrue(TokenBarMCPSanitizer.detectSensitiveLeakage(in: quotasRaw).isEmpty,
                      "Expected zero leakage, got: \(TokenBarMCPSanitizer.detectSensitiveLeakage(in: quotasRaw))")
        XCTAssertFalse(quotasRaw.contains("codex-secret@example.com"))
        XCTAssertFalse(quotasRaw.contains("claude-secret@example.com"))
        XCTAssertFalse(quotasRaw.contains("/Users/synthetic-secret"))
        XCTAssertFalse(quotasRaw.contains("claude-relay.internal"))
        XCTAssertFalse(quotasRaw.contains("Reserve Hidden"))
        XCTAssertFalse(quotasRaw.contains(created.rawToken))

        let quotasObj = try parseJSON(quotasRaw)
        let result = try XCTUnwrap(quotasObj["result"] as? [String: Any])
        let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        let accounts = try XCTUnwrap(structured["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.count, 2)

        let codex = try XCTUnwrap(accounts.first { ($0["provider"] as? String) == "codex" })
        let claude = try XCTUnwrap(accounts.first { ($0["provider"] as? String) == "claude" })

        XCTAssertEqual(codex["freshness"] as? String, "fresh")
        XCTAssertEqual(codex["status"] as? String, "connected")
        XCTAssertEqual((codex["windows"] as? [[String: Any]])?.count, 2)

        XCTAssertEqual(claude["freshness"] as? String, "stale")
        XCTAssertEqual(claude["status"] as? String, "stale")
        XCTAssertEqual(claude["reason"] as? String, "source_stale")
        XCTAssertEqual((claude["windows"] as? [[String: Any]])?.count, 1)

        // Sources tool also differentiates fresh vs stale with zero path/host leakage.
        let sourcesRaw = try XCTUnwrap(server.handleLine(
            #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"tokenbar_list_sources","arguments":{}}}"#,
            now: now
        ))
        XCTAssertTrue(TokenBarMCPSanitizer.detectSensitiveLeakage(in: sourcesRaw).isEmpty)
        let sourcesObj = try parseJSON(sourcesRaw)
        let sourcesResult = try XCTUnwrap(sourcesObj["result"] as? [String: Any])
        let sourcesStructured = try XCTUnwrap(sourcesResult["structuredContent"] as? [String: Any])
        let sources = try XCTUnwrap(sourcesStructured["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.count, 2)
        XCTAssertTrue(sources.contains { ($0["status"] as? String) == "fresh" })
        XCTAssertTrue(sources.contains { ($0["status"] as? String) == "stale" })
    }

    func testQuotaHistoryAndSingleAccountLookup() throws {
        let now = Date(timeIntervalSince1970: 1_798_500_000)
        let store = TokenBarMCPConnectionStore(directory: tempDir)
        let created = try store.createConnection(clientName: "Antigravity", now: now)
        let server = TokenBarMCPServer(
            connectionStore: store,
            provider: SyntheticTokenBarMCPDataProvider(),
            defaultToken: created.rawToken
        )

        let codexID = SyntheticTokenBarMCPDataProvider.codexAccountID.uuidString
        let historyRaw = try XCTUnwrap(server.handleLine(
            """
            {"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"tokenbar_get_quota_history","arguments":{"accountId":"\(codexID)","range":"1h"}}}
            """,
            now: now
        ))
        XCTAssertTrue(TokenBarMCPSanitizer.detectSensitiveLeakage(in: historyRaw).isEmpty)
        let historyObj = try parseJSON(historyRaw)
        let result = try XCTUnwrap(historyObj["result"] as? [String: Any])
        let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        let series = try XCTUnwrap(structured["series"] as? [[String: Any]])
        XCTAssertEqual(series.count, 1)
        let points = try XCTUnwrap(series.first?["points"] as? [[String: Any]])
        XCTAssertEqual(points.count, 3)

        let accountRaw = try XCTUnwrap(server.handleLine(
            """
            {"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"tokenbar_get_account_quota","arguments":{"accountId":"\(codexID)"}}}
            """,
            now: now
        ))
        let accountObj = try parseJSON(accountRaw)
        let accountResult = try XCTUnwrap(accountObj["result"] as? [String: Any])
        let accountStructured = try XCTUnwrap(accountResult["structuredContent"] as? [String: Any])
        XCTAssertEqual(accountStructured["accountID"] as? String, codexID)
        XCTAssertEqual(accountStructured["freshness"] as? String, "fresh")
    }

    func testAnonymousExpiredRotatedAndRevokedRejectionAndHashAtRest() throws {
        let now = Date(timeIntervalSince1970: 1_798_500_000)
        let store = TokenBarMCPConnectionStore(directory: tempDir)
        let created = try store.createConnection(clientName: "Gemini CLI", ttl: 30 * 86_400, now: now)

        // Verify token is SHA-256 hashed at rest and plaintext is never written to disk.
        let diskBytes = try String(contentsOf: tempDir.appendingPathComponent(TokenBarMCPConnectionStore.fileName), encoding: .utf8)
        XCTAssertFalse(diskBytes.contains(created.rawToken))
        XCTAssertTrue(diskBytes.contains(TokenBarMCPConnectionStore.hashToken(created.rawToken)))

        // 1. Anonymous (missing token) rejected.
        let anonServer = TokenBarMCPServer(
            connectionStore: store,
            provider: SyntheticTokenBarMCPDataProvider(),
            defaultToken: nil
        )
        let anonObj = try parseJSON(anonServer.handleLine(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tokenbar_get_status","arguments":{}}}"#,
            now: now
        ))
        let anonErr = try XCTUnwrap(anonObj["error"] as? [String: Any])
        XCTAssertEqual(anonErr["code"] as? Int, -32001)
        XCTAssertTrue((anonErr["message"] as? String)?.contains("missing_token") == true)

        // 2. Expired token (31 days later) rejected.
        let authedServer = TokenBarMCPServer(
            connectionStore: store,
            provider: SyntheticTokenBarMCPDataProvider(),
            defaultToken: created.rawToken
        )
        let expiredObj = try parseJSON(authedServer.handleLine(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"tokenbar_get_status","arguments":{}}}"#,
            now: now.addingTimeInterval(31 * 86_400)
        ))
        let expiredErr = try XCTUnwrap(expiredObj["error"] as? [String: Any])
        XCTAssertEqual(expiredErr["code"] as? Int, -32001)
        XCTAssertTrue((expiredErr["message"] as? String)?.contains("expired_token") == true)

        // 3. Rotate invalidates old token immediately, new token works.
        let rotated = try store.rotateConnection(id: created.record.id, now: now.addingTimeInterval(60))
        let oldAfterRotate = try parseJSON(authedServer.handleLine(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"tokenbar_get_status","arguments":{}}}"#,
            now: now.addingTimeInterval(65)
        ))
        XCTAssertEqual((oldAfterRotate["error"] as? [String: Any])?["code"] as? Int, -32001)

        let rotatedServer = TokenBarMCPServer(
            connectionStore: store,
            provider: SyntheticTokenBarMCPDataProvider(),
            defaultToken: rotated.rawToken
        )
        let okAfterRotate = try parseJSON(rotatedServer.handleLine(
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"tokenbar_get_status","arguments":{}}}"#,
            now: now.addingTimeInterval(65)
        ))
        XCTAssertNil(okAfterRotate["error"])

        // 4. Revoke rejects immediately.
        _ = try store.revokeConnection(id: created.record.id, now: now.addingTimeInterval(70))
        let revokedObj = try parseJSON(rotatedServer.handleLine(
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"tokenbar_get_status","arguments":{}}}"#,
            now: now.addingTimeInterval(75)
        ))
        let revokedErr = try XCTUnwrap(revokedObj["error"] as? [String: Any])
        XCTAssertEqual(revokedErr["code"] as? Int, -32001)
        XCTAssertTrue((revokedErr["message"] as? String)?.contains("revoked_token") == true)
    }

    @MainActor
    func testAppStoreParityAndSelfTest() throws {
        let now = Date(timeIntervalSince1970: 1_798_500_000)
        let suiteName = "tokenbar.mcp.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appStore = AppStore(directory: tempDir, startTimers: false, defaults: defaults, startInDemo: false)
        let account = AccountConfig(
            id: UUID(),
            provider: .codex,
            name: "Codex Parity",
            method: .localFile,
            location: "/Users/private-parity/.codex/auth.json",
            sourceAccountID: "parity-1",
            enabled: true,
            serviceLabel: "Codex Pro"
        )
        let reading = AccountReading(
            status: .connected,
            checkedAt: now.addingTimeInterval(-5),
            lastSuccessAt: now.addingTimeInterval(-10),
            windows: [
                QuotaWindow(id: "w-5h", label: "5 小时", remainingPercent: 77, resetsAt: now.addingTimeInterval(7_200), startsAt: now.addingTimeInterval(-3_600), group: "default"),
                QuotaWindow(id: "w-res", label: "Reserve", remainingPercent: 100, group: "reserve")
            ],
            email: "parity-secret@example.com",
            detail: "正常",
            sourceCollectedAt: now.addingTimeInterval(-10),
            sourceCollectedAtPresent: true
        )
        appStore.accounts = [account]
        appStore.setReading(reading, for: account)

        let mcpProvider = AppStoreMCPDataProvider(store: appStore)
        let quotas = mcpProvider.listQuotas(providerFilter: nil, freshnessFilter: nil, includeDisabled: false, at: now)
        XCTAssertEqual(quotas.count, 1)
        XCTAssertEqual(quotas[0].accountID, account.id.uuidString)
        XCTAssertEqual(quotas[0].freshness, reading.freshnessLevel(at: now).rawValue)
        XCTAssertEqual(quotas[0].status, reading.displayStatus(at: now).rawValue)
        XCTAssertEqual(quotas[0].windows.count, 1)
        XCTAssertEqual(quotas[0].windows[0].remainingPercent, 77)

        // Active profile pointer stores zero secrets.
        TokenBarMCPActiveProfile.save(activeDirectory: tempDir, isCloudProfile: false, in: tempDir, now: now)
        let resolved = TokenBarMCPActiveProfile.resolveDirectory(baseDirectory: tempDir)
        XCTAssertEqual(resolved.standardizedFileURL.path, tempDir.standardizedFileURL.path)

        // Built-in self-test passes all checks.
        let report = TokenBarMCPServer.runSelfTest(now: now)
        XCTAssertTrue(report.allPassed, "Self-test failures: \(report.checks.filter { !$0.passed })")
    }
}
