import XCTest
@testable import TokenBar

final class ProviderDispatchTests: XCTestCase {
    func testFetchConstructsOnlySelectedProviderAndForwardsAccountAndRange() async throws {
        let now = Date(timeIntervalSince1970: 1_791_763_200)
        let client = ProviderClient(credentialKeychain: OAuthFakeKeychain(), httpReader: { _ in
            XCTFail("Synthetic dispatch must not use HTTP")
            throw ProviderError.unavailable
        })
        for kind in ProviderKind.allCases {
            let method: ConnectionMethod = kind == .grok ? .grokCLI : kind == .snapshot ? .snapshotFile : .localFile
            let config = AccountConfig(provider: kind, name: "Fixture", method: method, location: "/fixture/unused")
            let expected = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, name: kind.rawValue)
            var constructed: [ProviderKind] = []
            let reading = try await client.fetch(config, range: .day, makeProvider: { selected, _ in
                constructed.append(selected)
                return DispatchFixtureProvider(expectedAccount: config, reading: expected)
            })
            XCTAssertEqual(constructed, [kind])
            XCTAssertEqual(reading, expected)
        }
    }

    func testMismatchedConnectionsFailBeforeConstructingAnyProvider() async {
        let client = ProviderClient(credentialKeychain: OAuthFakeKeychain(), httpReader: { _ in
            XCTFail("Invalid configurations must not use HTTP")
            throw ProviderError.unavailable
        })
        for kind in ProviderKind.allCases {
            let config = AccountConfig(provider: kind, name: "Fixture", method: kind == .snapshot ? .localFile : .snapshotFile,
                                       location: "/fixture/unused")
            var constructed = false
            do {
                _ = try await client.fetch(config, makeProvider: { _, _ in
                    constructed = true
                    return DispatchFixtureProvider(expectedAccount: config,
                        reading: AccountReading(status: .unavailable, checkedAt: Date(), lastSuccessAt: nil))
                })
                XCTFail("Expected invalid configuration for \(kind)")
            } catch { XCTAssertEqual(error as? ProviderError, .invalidConfiguration) }
            XCTAssertFalse(constructed)
        }
    }

    func testDefaultDispatchReadsSyntheticFixturesForAllFourProviders() async throws {
        let now = Date(timeIntervalSince1970: 1_791_763_200)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-Dispatch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for kind in ProviderKind.allCases {
            let file = directory.appendingPathComponent(kind.rawValue)
            let payload: String
            let method: ConnectionMethod
            switch kind {
            case .codex:
                method = .localFile
                payload = #"{"tokens":{"access_token":"synthetic-dispatch"}}"#
            case .claude:
                method = .localFile
                payload = #"{"claudeAiOauth":{"accessToken":"synthetic-dispatch"}}"#
            case .grok:
                method = .grokCLI
                payload = """
                #!/bin/sh
                IFS= read -r first
                printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
                IFS= read -r second
                printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"config":{"creditUsagePercent":20}}}'
                while IFS= read -r ignored; do :; done
                """
            case .snapshot:
                method = .snapshotFile
                payload = #"{"collectedAt":1791763200,"status":"connected","windows":[{"id":"fixture","label":"Fixture","remainingPercent":73}]}"#
            }
            try Data(payload.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: kind == .grok ? 0o700 : 0o600], ofItemAtPath: file.path)
            let client = ProviderClient(now: { now }, credentialKeychain: OAuthFakeKeychain(), httpReader: { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.host, kind == .codex ? "chatgpt.com" : "api.anthropic.com")
                XCTAssertTrue(kind == .codex || kind == .claude)
                return Data((kind == .codex ? #"{"rate_limit":{"primary_window":{"used_percent":12}}}"# : #"{"five_hour":{"utilization":34}}"#).utf8)
            })
            let config = AccountConfig(provider: kind, name: "Fixture", method: method, location: file.path)
            let reading = try await client.fetch(config)
            XCTAssertEqual(reading.status, .connected, "\(kind)")
            let expected: [ProviderKind: Double] = [.codex: 88, .claude: 66, .grok: 80, .snapshot: 73]
            XCTAssertEqual(reading.windows.first?.remainingPercent, expected[kind], "\(kind)")
        }
    }

    func testOpaqueCredentialIdentitySurvivesTokenRotationAndDiffersByLocation() async throws {
        for kind in [ProviderKind.codex, .claude] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let first = directory.appendingPathComponent("one.json")
            let second = directory.appendingPathComponent("two.json")
            func write(_ token: String, to url: URL) throws {
                let auth: [String: Any] = kind == .codex ? ["tokens": ["access_token": token]] : ["claudeAiOauth": ["accessToken": token]]
                try JSONSerialization.data(withJSONObject: auth).write(to: url)
            }
            try write("synthetic-a", to: first)
            try write("synthetic-b", to: second)
            let client = ProviderClient(credentialKeychain: OAuthFakeKeychain(), httpReader: { _ in
                Data((kind == .codex ? #"{"rate_limit":{"primary_window":{"used_percent":12}}}"# : #"{"five_hour":{"utilization":12}}"#).utf8)
            })
            let account = AccountConfig(provider: kind, name: "Fixture", method: .localFile, location: first.path)
            let original = try await client.fetch(account)
            try write("synthetic-rotated", to: first)
            let rotated = try await client.fetch(account)
            var otherAccount = account
            otherAccount.location = second.path
            let other = try await client.fetch(otherAccount)
            XCTAssertEqual(original.identityKey, rotated.identityKey)
            XCTAssertNotEqual(original.identityKey, other.identityKey)
            XCTAssertFalse(original.identityKey?.contains("synthetic") ?? true)
        }
    }

    func testUnauthorizedUsageRefreshesAndRetriesOnceForBothOAuthProviders() async throws {
        for kind in [ProviderKind.codex, .claude] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("oauth-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let auth: [String: Any] = kind == .codex
                ? ["tokens": ["access_token": "synthetic-old", "refresh_token": "synthetic-refresh"]]
                : ["claudeAiOauth": ["accessToken": "synthetic-old", "refreshToken": "synthetic-refresh"]]
            try JSONSerialization.data(withJSONObject: auth).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let server = OAuthFixtureServer(kind: kind)
            let client = ProviderClient(credentialKeychain: OAuthFakeKeychain(), httpReader: { try await server.read($0) })
            let account = AccountConfig(provider: kind, name: "Fixture", method: .localFile, location: file.path)
            let reading = try await client.fetch(account)
            XCTAssertEqual(reading.status, .connected)
            let calls = await server.calls
            XCTAssertEqual(calls, ["GET old", "POST refresh", "GET new"])
        }
    }

    func testSecondUnauthorizedResponseDoesNotRefreshAgain() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("oauth-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"tokens":{"access_token":"synthetic-old","refresh_token":"synthetic-refresh"}}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let server = OAuthFixtureServer(kind: .codex, rejectRetry: true)
        let client = ProviderClient(credentialKeychain: OAuthFakeKeychain(), httpReader: { try await server.read($0) })
        do {
            _ = try await client.fetch(AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: file.path))
            XCTFail("Expected login requirement")
        } catch { XCTAssertEqual(error as? ProviderError, .needsAuth) }
        let calls = await server.calls
        XCTAssertEqual(calls, ["GET old", "POST refresh", "GET new"])
    }
}

private actor OAuthFixtureServer {
    let kind: ProviderKind
    let rejectRetry: Bool
    var calls: [String] = []

    init(kind: ProviderKind, rejectRetry: Bool = false) {
        self.kind = kind
        self.rejectRetry = rejectRetry
    }

    func read(_ request: URLRequest) throws -> Data {
        if request.httpMethod == "POST" {
            calls.append("POST refresh")
            return Data(#"{"access_token":"synthetic-new","refresh_token":"synthetic-next","expires_in":3600}"#.utf8)
        }
        let isNew = request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-new"
        calls.append(isNew ? "GET new" : "GET old")
        if !isNew || rejectRetry { throw ProviderError.unauthorized }
        return Data((kind == .codex ? #"{"rate_limit":{"primary_window":{"used_percent":12}}}"# : #"{"five_hour":{"utilization":12}}"#).utf8)
    }
}

private struct DispatchFixtureProvider: QuotaProvider {
    static let kind: ProviderKind = .snapshot
    let expectedAccount: AccountConfig
    let reading: AccountReading

    func fetch(_ account: AccountConfig, range: QuotaHistoryRange) async throws -> AccountReading {
        XCTAssertEqual(account, expectedAccount)
        XCTAssertEqual(range, .day)
        return reading
    }
}
