import XCTest
@testable import TokenBar

final class OAuthCredentialTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_791_504_000)

    func testClaudeRefreshPreservesUnrelatedFieldsAndFilePermissions() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)), mode: 0o640)
        let calls = OAuthHTTPCalls()
        let instant = now
        let result = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
            read: { XCTFail("File credentials must use bounded file reads"); return Data() }, keychain: OAuthFakeKeychain()) { request in
                await calls.record(request)
                XCTAssertEqual(request.url?.absoluteString, "https://console.anthropic.com/v1/oauth/token")
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.timeoutInterval, 15)
                let body = try oauthObject(XCTUnwrap(request.httpBody))
                XCTAssertEqual(body["grant_type"] as? String, "refresh_token")
                XCTAssertEqual(body["refresh_token"] as? String, "synthetic-refresh-old")
                XCTAssertEqual(body["client_id"] as? String, "9d1c250a-e61b-44d9-88ed-5944d1962f5e")
                return try oauthData(["access_token": "synthetic-access-new", "refresh_token": "synthetic-refresh-new", "expires_in": 3_600])
            }
        let stored = try oauthObject(Data(contentsOf: fixture.url))
        let oauth = try XCTUnwrap(stored["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(oauth["accessToken"] as? String, "synthetic-access-new")
        XCTAssertEqual(oauth["refreshToken"] as? String, "synthetic-refresh-new")
        XCTAssertEqual((oauth["expiresAt"] as? NSNumber)?.doubleValue, (instant.timeIntervalSince1970 + 3_600) * 1_000)
        XCTAssertEqual(oauth["retained"] as? String, "nested-metadata")
        XCTAssertEqual(stored["retained"] as? String, "root-metadata")
        XCTAssertEqual((result["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-access-new")
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), ["auth.json"])
        let count = await calls.count
        XCTAssertEqual(count, 1)
    }

    func testExpiredCodexJWTRefreshesAndPreservesFields() async throws {
        let token = try jwt(expiration: now.addingTimeInterval(-1))
        let fixture = try OAuthFileFixture(["tokens": ["access_token": token, "refresh_token": "synthetic-refresh-old", "account_id": "synthetic-account", "retained": "nested"], "retained": "root"])
        let result = try await OAuthCredentialCoordinator().credential(kind: .codex, location: .file(fixture.url.path), now: now,
            read: { Data() }, keychain: OAuthFakeKeychain()) { request in
                XCTAssertEqual(request.url?.absoluteString, "https://auth.openai.com/oauth/token")
                let body = try oauthObject(XCTUnwrap(request.httpBody))
                XCTAssertEqual(body["client_id"] as? String, "app_EMoamEEZ73f0CkXaXp7hrann")
                XCTAssertEqual(body["scope"] as? String, "openid profile email")
                return try oauthData(["access_token": "synthetic-access-new", "refresh_token": "synthetic-refresh-new", "id_token": "synthetic-id-new"])
            }
        let tokens = try XCTUnwrap(result["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, "synthetic-access-new")
        XCTAssertEqual(tokens["refresh_token"] as? String, "synthetic-refresh-new")
        XCTAssertEqual(tokens["id_token"] as? String, "synthetic-id-new")
        XCTAssertEqual(tokens["account_id"] as? String, "synthetic-account")
        XCTAssertEqual(tokens["retained"] as? String, "nested")
        XCTAssertEqual(result["retained"] as? String, "root")
        XCTAssertEqual(result["last_refresh"] as? String, ISO8601DateFormatter().string(from: now))
        XCTAssertEqual(try Data(contentsOf: fixture.url), try oauthData(result, sorted: true))
    }

    func testInvalidGrantNeedsAuthAndDoesNotModifyFile() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)))
        let original = try Data(contentsOf: fixture.url)
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: OAuthFakeKeychain()) { _ in try oauthData(["error": "invalid_grant"]) }
            XCTFail("Expected needsAuth")
        } catch { XCTAssertEqual(error as? ProviderError, .needsAuth) }
        XCTAssertEqual(try Data(contentsOf: fixture.url), original)
    }

    func testConcurrentOfficialRefreshWinsWithoutOverwritingItsCredential() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)))
        var official = claude(expiration: now.addingTimeInterval(7_200))
        official["claudeAiOauth"] = ["accessToken": "synthetic-official-access", "refreshToken": "synthetic-official-refresh", "expiresAt": now.addingTimeInterval(7_200).timeIntervalSince1970 * 1_000]
        let officialData = try oauthData(official)
        let result = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
            read: { Data() }, keychain: OAuthFakeKeychain()) { _ in
                try officialData.write(to: fixture.url)
                return try oauthData(["access_token": "synthetic-discarded-access", "refresh_token": "synthetic-discarded-refresh", "expires_in": 3_600])
            }
        XCTAssertEqual((result["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-official-access")
        XCTAssertEqual(try Data(contentsOf: fixture.url), officialData)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), ["auth.json"])
    }

    func testUnwritableFileWaitsForOfficialClientWithoutCallingEndpoint() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)), mode: 0o400)
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: OAuthFakeKeychain()) { _ in
                    XCTFail("A rotating token must never be requested before write-back is proved")
                    throw ProviderError.unavailable
                }
            XCTFail("Expected awaitingClientRefresh")
        } catch { XCTAssertEqual(error as? ProviderError, .awaitingClientRefresh) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), ["auth.json"])
    }

    func testKeychainNoOpUpdateFailureWaitsWithoutCallingEndpoint() async throws {
        let keychain = OAuthFakeKeychain(data: try oauthData(claude(expiration: now.addingTimeInterval(-1))), rejectsUpdates: true)
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .keychain(service: "synthetic-service", account: "synthetic-account"), now: now,
                read: { try keychain.read(service: "synthetic-service", account: "synthetic-account") }, keychain: keychain) { _ in
                    XCTFail("Denied no-op update must prevent token rotation")
                    throw ProviderError.unavailable
                }
            XCTFail("Expected awaitingClientRefresh")
        } catch { XCTAssertEqual(error as? ProviderError, .awaitingClientRefresh) }
        XCTAssertEqual(keychain.updates, 1)
    }

    func testKeychainProvesNoOpThenUpdatesExistingItem() async throws {
        let original = try oauthData(claude(expiration: now.addingTimeInterval(-1)))
        let keychain = OAuthFakeKeychain(data: original)
        let result = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .keychain(service: "synthetic-service", account: nil), now: now,
            read: { try keychain.read(service: "synthetic-service", account: nil) }, keychain: keychain) { _ in
                XCTAssertEqual(keychain.updates, 1)
                XCTAssertEqual(try keychain.read(service: "synthetic-service", account: nil), original)
                return try oauthData(["access_token": "synthetic-access-new", "expires_in": 3_600])
            }
        XCTAssertEqual(keychain.updates, 2)
        let stored = try oauthObject(keychain.read(service: "synthetic-service", account: nil))
        XCTAssertEqual((stored["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-access-new")
        XCTAssertEqual((stored["claudeAiOauth"] as? [String: Any])?["refreshToken"] as? String, "synthetic-refresh-old")
        XCTAssertEqual((result["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-access-new")
    }

    func testSingleFlightRefreshesSharedCredentialLocationOnlyOnce() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)))
        let coordinator = OAuthCredentialCoordinator()
        let calls = OAuthHTTPCalls()
        let instant = now
        let fetch: @Sendable () async throws -> [String: Any] = {
            try await coordinator.credential(kind: .claude, location: .file(fixture.url.path), now: instant,
                read: { Data() }, keychain: OAuthFakeKeychain()) { request in
                    await calls.record(request)
                    try await Task.sleep(nanoseconds: 50_000_000)
                    return try oauthData(["access_token": "synthetic-access-new", "refresh_token": "synthetic-refresh-new", "expires_in": 3_600])
                }
        }
        async let first = fetch()
        async let second = fetch()
        let values = try await [first, second]
        for value in values {
            XCTAssertEqual((value["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-access-new")
        }
        let count = await calls.count
        XCTAssertEqual(count, 1)
    }

    func testForcedRefreshUsesOfficialClientsNewerTokenWithoutCallingEndpoint() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(3_600)))
        let result = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), forceRefresh: true,
            rejectedToken: "synthetic-already-replaced-token", now: now, read: { Data() }, keychain: OAuthFakeKeychain()) { _ in
                XCTFail("The official client already replaced the rejected access token")
                throw ProviderError.unavailable
            }
        XCTAssertEqual((result["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-access-old")
    }

    func testMetadataChangeAtKeychainWriteRetriesWithoutDiscardingRotatedToken() async throws {
        let original = try oauthData(claude(expiration: now.addingTimeInterval(-1)))
        var changed = claude(expiration: now.addingTimeInterval(-1))
        changed["concurrentMetadata"] = "official-client-metadata"
        var oauth = try XCTUnwrap(changed["claudeAiOauth"] as? [String: Any])
        oauth["concurrentNestedMetadata"] = "retained"
        changed["claudeAiOauth"] = oauth
        let keychain = OAuthFakeKeychain(data: original, metadataOnSecondUpdate: try oauthData(changed))
        let result = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .keychain(service: "synthetic-service", account: nil), now: now,
            read: { try keychain.read(service: "synthetic-service", account: nil) }, keychain: keychain) { _ in
                return try oauthData(["access_token": "synthetic-access-new", "refresh_token": "synthetic-refresh-new", "expires_in": 3_600])
            }
        XCTAssertEqual(keychain.updates, 3)
        let stored = try oauthObject(keychain.read(service: "synthetic-service", account: nil))
        let storedOAuth = try XCTUnwrap(stored["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(storedOAuth["accessToken"] as? String, "synthetic-access-new")
        XCTAssertEqual(storedOAuth["refreshToken"] as? String, "synthetic-refresh-new")
        XCTAssertEqual(storedOAuth["concurrentNestedMetadata"] as? String, "retained")
        XCTAssertEqual(stored["concurrentMetadata"] as? String, "official-client-metadata")
        XCTAssertEqual(result["concurrentMetadata"] as? String, "official-client-metadata")
    }

    func testSymlinkCredentialWaitsWithoutCallingEndpoint() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)))
        let original = try Data(contentsOf: fixture.url)
        let link = fixture.directory.appendingPathComponent("linked-auth.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: fixture.url.path)
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(link.path), now: now,
                read: { Data() }, keychain: OAuthFakeKeychain()) { _ in
                    XCTFail("A symlink credential cannot prove safe write-back")
                    throw ProviderError.unavailable
                }
            XCTFail("Expected awaitingClientRefresh")
        } catch { XCTAssertEqual(error as? ProviderError, .awaitingClientRefresh) }
        XCTAssertEqual(try Data(contentsOf: fixture.url), original)
        XCTAssertTrue(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }

    func testPhysicalPathAliasesShareOneRefreshFlight() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)))
        let alias = fixture.directory.appendingPathComponent("same-directory")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: ".")
        let firstLocation = CredentialLocation.file(fixture.url.path)
        let secondLocation = CredentialLocation.file(alias.appendingPathComponent("auth.json").path)
        XCTAssertNotEqual(firstLocation, secondLocation)
        XCTAssertEqual(firstLocation.identityLocation, secondLocation.identityLocation)
        let coordinator = OAuthCredentialCoordinator()
        let calls = OAuthHTTPCalls()
        let instant = now
        let fetch: @Sendable (CredentialLocation) async throws -> [String: Any] = { location in
            try await coordinator.credential(kind: .claude, location: location, now: instant,
                read: { Data() }, keychain: OAuthFakeKeychain()) { request in
                    await calls.record(request)
                    try await Task.sleep(nanoseconds: 50_000_000)
                    return try oauthData(["access_token": "synthetic-access-new", "refresh_token": "synthetic-refresh-new", "expires_in": 3_600])
                }
        }
        async let first = fetch(firstLocation)
        async let second = fetch(secondLocation)
        let values = try await [first, second]
        for value in values {
            XCTAssertEqual((value["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-access-new")
        }
        let count = await calls.count
        XCTAssertEqual(count, 1)
    }

    func testInvalidGrantAfterOfficialClientRefreshUsesItsNewCredential() async throws {
        let fixture = try OAuthFileFixture(claude(expiration: now.addingTimeInterval(-1)))
        var official = claude(expiration: now.addingTimeInterval(7_200))
        official["claudeAiOauth"] = ["accessToken": "synthetic-official-access", "refreshToken": "synthetic-official-refresh", "expiresAt": now.addingTimeInterval(7_200).timeIntervalSince1970 * 1_000]
        let officialData = try oauthData(official)
        let result = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
            read: { Data() }, keychain: OAuthFakeKeychain()) { _ in
                try officialData.write(to: fixture.url)
                return try oauthData(["error": "invalid_grant"])
            }
        XCTAssertEqual((result["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "synthetic-official-access")
        XCTAssertEqual(try Data(contentsOf: fixture.url), officialData)
    }

    private func claude(expiration: Date) -> [String: Any] {
        ["claudeAiOauth": ["accessToken": "synthetic-access-old", "refreshToken": "synthetic-refresh-old", "expiresAt": expiration.timeIntervalSince1970 * 1_000, "retained": "nested-metadata"], "retained": "root-metadata"]
    }

    private func jwt(expiration: Date) throws -> String {
        func segment(_ object: Any) throws -> String {
            try oauthData(object).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return try segment(["alg": "none"]) + "." + segment(["exp": expiration.timeIntervalSince1970]) + ".synthetic-signature"
    }
}

func oauthData(_ object: Any, sorted: Bool = false) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: sorted ? [.sortedKeys] : [])
}

func oauthObject(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

final class OAuthFileFixture: @unchecked Sendable {
    let directory: URL
    let url: URL

    init(_ object: Any, mode: Int = 0o600) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-oauth-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        url = directory.appendingPathComponent("auth.json")
        try oauthData(object).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private actor OAuthHTTPCalls {
    private(set) var count = 0
    func record(_ request: URLRequest) { count += 1 }
}

final class OAuthFakeKeychain: CredentialKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data
    private var updateCount = 0
    var rejectsUpdates: Bool
    private let metadataOnSecondUpdate: Data?
    private var recovery: [String: Data] = [:]
    var rejectsRecoverySaves = false
    var rejectsRecoveryDeletes = false
    var recoverySaveCount = 0

    init(data: Data = Data(), rejectsUpdates: Bool = false, metadataOnSecondUpdate: Data? = nil) {
        self.data = data
        self.rejectsUpdates = rejectsUpdates
        self.metadataOnSecondUpdate = metadataOnSecondUpdate
    }

    var updates: Int { lock.lock(); defer { lock.unlock() }; return updateCount }

    func read(service: String, account: String?) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    func update(_ data: Data, replacing original: Data, service: String, account: String?) throws {
        lock.lock(); defer { lock.unlock() }
        updateCount += 1
        guard !rejectsUpdates else { throw ProviderError.awaitingClientRefresh }
        if updateCount == 2, let metadataOnSecondUpdate {
            self.data = metadataOnSecondUpdate
            throw CredentialWriteError.changed(metadataOnSecondUpdate)
        }
        guard self.data == original else { throw CredentialWriteError.changed(self.data) }
        self.data = data
    }
}


extension OAuthFakeKeychain {
    var savedRecovery: [String: Data] { lock.lock(); defer { lock.unlock() }; return recovery }

    func readRecovery(account: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return recovery[account]
    }

    func saveRecovery(_ data: Data, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        recoverySaveCount += 1
        guard !rejectsRecoverySaves else { throw ProviderError.awaitingClientRefresh }
        recovery[account] = data
    }

    func deleteRecovery(account: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !rejectsRecoveryDeletes else { throw ProviderError.awaitingClientRefresh }
        recovery[account] = nil
    }

    func recoveryRecords() throws -> [String: Data] { savedRecovery }

}
