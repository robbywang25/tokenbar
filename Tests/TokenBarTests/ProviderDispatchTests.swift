import XCTest
@testable import TokenBar

final class ProviderDispatchTests: XCTestCase {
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
