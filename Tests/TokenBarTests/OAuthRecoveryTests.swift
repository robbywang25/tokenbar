import XCTest
import Darwin
@testable import TokenBar

final class OAuthRecoveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_791_504_000)
    private var rotated: Data { get throws { try oauthData(["access_token": "synthetic-new-access", "refresh_token": "synthetic-new-refresh", "expires_in": 3_600]) } }

    @MainActor
    func testAccountRemovalReportsRecoveryDeletionFailureAndClearsIssueAfterSuccess() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let location = CredentialLocation.file(fixture.url.path)
        let key = OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: location)
        let record = Data("synthetic-credential-snapshot".utf8)
        try keychain.saveRecovery(record, account: key)
        keychain.rejectsRecoveryDeletes = true
        let suite = "TokenBarTests.OAuthRemoval." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(directory: fixture.directory.appendingPathComponent("state"),
            client: ProviderClient(credentialKeychain: keychain), startTimers: false, defaults: defaults)
        defer { store.stop() }
        let account = AccountConfig(provider: .claude, name: "Synthetic", method: .localFile, location: fixture.url.path)
        let other = AccountConfig(provider: .claude, name: "Other", method: .localFile, location: fixture.url.path + ".other")
        store.accounts = [account, other]
        store.setIssue(.localConnectionFailed, "Unrelated issue")

        XCTAssertNil(store.accountRegistry.remove(account))
        await store.accountRegistry.recoveryCleanupTask?.value
        XCTAssertEqual(store.accounts.map(\.id), [other.id])
        XCTAssertEqual(keychain.savedRecovery[key], record)
        XCTAssertTrue(store.issues.contains { $0.key.rawValue == "oauthRecoveryCleanupFailed" },
            "A removed account's credential snapshot must not be left behind silently")

        keychain.rejectsRecoveryDeletes = false
        XCTAssertNil(store.accountRegistry.remove(other))
        await store.accountRegistry.recoveryCleanupTask?.value
        XCTAssertTrue(store.issues.contains { $0.key == .oauthRecoveryCleanupFailed },
            "An unrelated successful cleanup must not hide a remaining failure")
        XCTAssertNil(store.accountRegistry.remove(account))
        await store.accountRegistry.recoveryCleanupTask?.value
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
        XCTAssertFalse(store.issues.contains { $0.key.rawValue == "oauthRecoveryCleanupFailed" })
        XCTAssertTrue(store.issues.contains { $0.key == .localConnectionFailed })
    }

    @MainActor
    func testRecoveryCleanupCompletionDoesNotChangeIssuesAfterProfileSwitch() async throws {
        for fails in [true, false] {
            let fixture = try OAuthFileFixture(claude())
            let started = expectation(description: "Cleanup reached Keychain")
            let keychain = OAuthCleanupGate(started: started)
            keychain.base.rejectsRecoveryDeletes = fails
            defer { keychain.release.signal() }
            let suite = "TokenBarTests.OAuthRemovalProfile." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = AppStore(directory: fixture.directory.appendingPathComponent("first"),
                client: ProviderClient(credentialKeychain: keychain), startTimers: false, defaults: defaults)
            defer { store.stop() }
            let account = AccountConfig(provider: .claude, name: "Synthetic", method: .localFile, location: fixture.url.path)
            store.accounts = [account]
            XCTAssertNil(store.accountRegistry.remove(account))
            let cleanup = store.accountRegistry.recoveryCleanupTask
            await fulfillment(of: [started], timeout: 5)
            store.reloadProfile(StoreProfile(directory: fixture.directory.appendingPathComponent("second"), defaults: defaults))
            store.setIssue(.oauthRecoveryCleanupFailed, "New profile issue")
            let issues = store.issues
            keychain.release.signal()
            await cleanup?.value
            XCTAssertEqual(store.issues, issues, "Old profile cleanup must neither set nor clear the new profile's issue")
        }
    }

    func testExplicitRemovalKeepsInMemoryGrantWhenKeychainDeletionFails() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let coordinator = OAuthCredentialCoordinator()
        let location = CredentialLocation.file(fixture.url.path)
        let response = try rotated
        _ = try await coordinator.credential(kind: .claude, location: location, now: now,
            read: { Data() }, keychain: keychain) { _ in
                try self.permissions(0o500, fixture.directory)
                return response
            }
        defer { try? permissions(0o700, fixture.directory) }
        let saved = keychain.savedRecovery
        keychain.rejectsRecoveryDeletes = true
        await coordinator.removeRecovery(kind: .claude, location: location, keychain: keychain)
        XCTAssertEqual(keychain.savedRecovery, saved)
        // Remove the fake disk journal independently: only the coordinator's memory can supply this grant.
        keychain.rejectsRecoveryDeletes = false
        for key in saved.keys { try keychain.deleteRecovery(account: key) }
        let value = try await coordinator.credential(kind: .claude, location: location, now: now,
            read: { Data() }, keychain: keychain) { _ in
                XCTFail("Failed cleanup must retain the pending grant without another exchange")
                throw ProviderError.unavailable
            }
        XCTAssertEqual(access(value), "synthetic-new-access")
    }

    func testUnexpiredTokensLeaveOfficialClientFirstChanceUntilActualExpiration() async throws {
        for kind in [ProviderKind.claude, .codex] {
            let auth = kind == .claude ? claude(expiresIn: 1) : ["tokens": ["access_token": try jwt(expiresIn: 1), "refresh_token": "synthetic-old-refresh"]]
            let fixture = try OAuthFileFixture(auth)
            let original = try Data(contentsOf: fixture.url)
            let keychain = OAuthFakeKeychain()
            _ = try await OAuthCredentialCoordinator().credential(kind: kind, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: keychain) { _ in
                    XCTFail("Unexpired access tokens must not be refreshed early")
                    throw ProviderError.unavailable
                }
            XCTAssertEqual(try Data(contentsOf: fixture.url), original)
            XCTAssertEqual(keychain.recoverySaveCount, 0)
        }
    }

    func testInvalidClaudeExpiryDoesNotTriggerSpeculativeExchange() async throws {
        for expiry: Any in [true, NSNull(), "1"] {
            let fixture = try OAuthFileFixture(["claudeAiOauth": ["accessToken": "synthetic-old-access", "refreshToken": "synthetic-old-refresh", "expiresAt": expiry]])
            let keychain = OAuthFakeKeychain()
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: keychain) { _ in
                    XCTFail("Malformed expiry is not proof of an expired access token")
                    throw ProviderError.unavailable
                }
            XCTAssertTrue(keychain.savedRecovery.isEmpty)
        }
    }

    func testDirectoryMustPermitTrueReplacementBeforeCallingTokenEndpoint() async throws {
        let fixture = try OAuthFileFixture(claude())
        let original = try Data(contentsOf: fixture.url)
        try permissions(0o500, fixture.directory)
        defer { try? permissions(0o700, fixture.directory) }
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: OAuthFakeKeychain()) { _ in
                    XCTFail("Writable file alone does not prove atomic replacement")
                    throw ProviderError.unavailable
                }
            XCTFail("Expected awaitingClientRefresh")
        } catch { XCTAssertEqual(error as? ProviderError, .awaitingClientRefresh) }
        XCTAssertEqual(try Data(contentsOf: fixture.url), original)
    }

    func testFileWriteFailureKeepsFullGrantUsesAccessAndStartupRetriesWithoutExchange() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let coordinator = OAuthCredentialCoordinator()
        let location = CredentialLocation.file(fixture.url.path)
        let initial = try Data(contentsOf: fixture.url)
        let response = try rotated
        let value = try await coordinator.credential(kind: .claude, location: location, now: now, read: { Data() }, keychain: keychain) { _ in
            XCTAssertEqual(keychain.savedRecovery.count, 1, "Prepared journal must exist before exchange")
            try self.permissions(0o500, fixture.directory)
            return response
        }
        defer { try? permissions(0o700, fixture.directory) }
        XCTAssertEqual(access(value), "synthetic-new-access")
        XCTAssertEqual(try Data(contentsOf: fixture.url), initial)
        let key = OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: location)
        let record = try oauthObject(XCTUnwrap(keychain.savedRecovery[key]))
        let blob = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(record["credentialBlob"] as? String)))
        XCTAssertEqual(refresh(try oauthObject(blob)), "synthetic-new-refresh")
        let again = try await coordinator.credential(kind: .claude, location: location, forceRefresh: true, rejectedToken: "synthetic-new-access", now: now.addingTimeInterval(9_000), read: { Data() }, keychain: keychain) { _ in
            XCTFail("Pending write-back must suppress all further exchanges, including 401")
            throw ProviderError.unavailable
        }
        XCTAssertEqual(access(again), "synthetic-new-access")
        try permissions(0o700, fixture.directory)
        await OAuthCredentialCoordinator().recoverPending(keychain: keychain, eligibleRecoveryAccounts: Set(keychain.savedRecovery.keys))
        XCTAssertEqual(refresh(try oauthObject(Data(contentsOf: fixture.url))), "synthetic-new-refresh")
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testKeychainWriteFailureSurvivesNewCoordinatorAndReplaysOnStartup() async throws {
        let original = try oauthData(claude())
        let keychain = OAuthFakeKeychain(data: original)
        let location = CredentialLocation.keychain(service: "synthetic-service", account: "synthetic-account")
        let response = try rotated
        let value = try await OAuthCredentialCoordinator().credential(kind: .claude, location: location, now: now,
            read: { try keychain.read(service: "synthetic-service", account: "synthetic-account") }, keychain: keychain) { _ in
                keychain.rejectsUpdates = true
                return response
            }
        XCTAssertEqual(access(value), "synthetic-new-access")
        XCTAssertEqual(try keychain.read(service: "synthetic-service", account: nil), original)
        XCTAssertEqual(keychain.savedRecovery.count, 1)
        keychain.rejectsUpdates = false
        await OAuthCredentialCoordinator().recoverPending(keychain: keychain, eligibleRecoveryAccounts: Set(keychain.savedRecovery.keys))
        XCTAssertEqual(refresh(try oauthObject(keychain.read(service: "synthetic-service", account: nil))), "synthetic-new-refresh")
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    @MainActor
    func testStoreRecoveryLeavesDisabledCredentialsUntouchedUntilReenabled() async throws {
        let active = try OAuthFileFixture(claude())
        let disabled = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let response = try rotated
        for fixture in [active, disabled] {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: keychain) { _ in
                    try self.permissions(0o500, fixture.directory)
                    return response
                }
            try permissions(0o700, fixture.directory)
        }
        let disabledBytes = try Data(contentsOf: disabled.url)
        let disabledKey = OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: .file(disabled.url.path))
        let disabledRecord = try XCTUnwrap(keychain.savedRecovery[disabledKey])
        let refreshed = expectation(description: "Reenabled account refreshes after recovery")
        refreshed.expectedFulfillmentCount = 2
        let instant = now
        let client = ProviderClient(now: { instant }, credentialKeychain: keychain, httpReader: { request in
            XCTAssertEqual(request.httpMethod, "GET", "Recovery must never exchange tokens")
            XCTAssertEqual(self.refresh(try oauthObject(Data(contentsOf: disabled.url))), "synthetic-new-refresh")
            XCTAssertTrue(keychain.savedRecovery.isEmpty)
            refreshed.fulfill()
            return Data(#"{"five_hour":{"utilization":12}}"#.utf8)
        })
        let suite = "TokenBarTests.OAuthRecovery." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(directory: active.directory.appendingPathComponent("state"), client: client, startTimers: false, defaults: defaults)
        defer { store.stop() }
        let activeAccount = AccountConfig(provider: .claude, name: "Synthetic active", method: .localFile, location: active.url.path)
        var disabledAccount = AccountConfig(provider: .claude, name: "Synthetic disabled", method: .localFile, location: disabled.url.path)
        disabledAccount.enabled = false
        store.accounts = [activeAccount, disabledAccount]

        // Exercise the same trigger as startup without starting timers in a credential test.
        await store.recoverOAuthCredentials()
        XCTAssertEqual(refresh(try oauthObject(Data(contentsOf: active.url))), "synthetic-new-refresh")
        XCTAssertEqual(try Data(contentsOf: disabled.url), disabledBytes)
        XCTAssertEqual(keychain.savedRecovery, [disabledKey: disabledRecord])

        store.accountRegistry.setAccountEnabled(disabledAccount, enabled: true)
        await fulfillment(of: [refreshed], timeout: 5)
        XCTAssertEqual(refresh(try oauthObject(Data(contentsOf: disabled.url))), "synthetic-new-refresh")
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testReadFailureAfterExchangeDoesNotLoseReturnedGrant() async throws {
        let fixture = try OAuthFileFixture(claude())
        let original = try Data(contentsOf: fixture.url)
        let keychain = OAuthFakeKeychain()
        let response = try rotated
        let value = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
            read: { Data() }, keychain: keychain) { _ in
                try FileManager.default.removeItem(at: fixture.url)
                return response
            }
        XCTAssertEqual(access(value), "synthetic-new-access")
        XCTAssertEqual(keychain.savedRecovery.count, 1)
        try original.write(to: fixture.url)
        try permissions(0o600, fixture.url)
        await OAuthCredentialCoordinator().recoverPending(keychain: keychain, eligibleRecoveryAccounts: Set(keychain.savedRecovery.keys))
        XCTAssertEqual(refresh(try oauthObject(Data(contentsOf: fixture.url))), "synthetic-new-refresh")
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testRecoveryUsesOfficialNewerLoginEvenWhenJournalCleanupFails() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let coordinator = OAuthCredentialCoordinator()
        let response = try rotated
        let location = CredentialLocation.file(fixture.url.path)
        _ = try await coordinator.credential(kind: .claude, location: location, now: now, read: { Data() }, keychain: keychain) { _ in
            try self.permissions(0o500, fixture.directory)
            return response
        }
        try permissions(0o700, fixture.directory)
        var official = claude(expiresIn: 7_200)
        official["claudeAiOauth"] = ["accessToken": "synthetic-official-access", "refreshToken": "synthetic-third-refresh", "expiresAt": now.addingTimeInterval(7_200).timeIntervalSince1970 * 1_000]
        let bytes = try oauthData(official)
        try bytes.write(to: fixture.url)
        keychain.rejectsRecoverySaves = true
        keychain.rejectsRecoveryDeletes = true
        let latest = try await coordinator.credential(kind: .claude, location: location, forceRefresh: true, now: now,
            read: { Data() }, keychain: keychain) { _ in XCTFail("Official client is newer"); throw ProviderError.unavailable }
        XCTAssertEqual(access(latest), "synthetic-official-access")
        XCTAssertEqual(try Data(contentsOf: fixture.url), bytes)
        keychain.rejectsRecoverySaves = false
        keychain.rejectsRecoveryDeletes = false
        await OAuthCredentialCoordinator().recoverPending(keychain: keychain, eligibleRecoveryAccounts: Set(keychain.savedRecovery.keys))
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.url), bytes)
    }

    func testRecoveryJournalMustBeWritableBeforeRotation() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        keychain.rejectsRecoverySaves = true
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: keychain) { _ in XCTFail("Journal preflight failed"); throw ProviderError.unavailable }
            XCTFail("Expected awaitingClientRefresh")
        } catch { XCTAssertEqual(error as? ProviderError, .awaitingClientRefresh) }
    }

    func testTransientJournalFailureRetainsReturnedGrantInMemoryAndRetriesSave() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let coordinator = OAuthCredentialCoordinator()
        let response = try rotated
        let location = CredentialLocation.file(fixture.url.path)
        let first = try await coordinator.credential(kind: .claude, location: location, now: now, read: { Data() }, keychain: keychain) { _ in
            keychain.rejectsRecoverySaves = true
            return response
        }
        XCTAssertEqual(access(first), "synthetic-new-access")
        keychain.rejectsRecoverySaves = false
        let replay = try await coordinator.credential(kind: .claude, location: location, now: now, read: { Data() }, keychain: keychain) { _ in
            XCTFail("Returned grant was already retained in memory")
            throw ProviderError.unavailable
        }
        XCTAssertEqual(access(replay), "synthetic-new-access")
        XCTAssertEqual(refresh(try oauthObject(Data(contentsOf: fixture.url))), "synthetic-new-refresh")
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testUncertainExchangeLeavesPreparedRecordAndNeverCallsEndpointAgainAfterRestart() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let location = CredentialLocation.file(fixture.url.path)
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: location, now: now, read: { Data() }, keychain: keychain) { _ in throw ProviderError.unavailable }
            XCTFail("Expected failed exchange")
        } catch { XCTAssertEqual(error as? ProviderError, .unavailable) }
        XCTAssertEqual(keychain.savedRecovery.count, 1)
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: location, now: now, read: { Data() }, keychain: keychain) { _ in
                XCTFail("Uncertain rotation cannot be safely retried")
                throw ProviderError.unavailable
            }
            XCTFail("Expected awaitingClientRefresh")
        } catch { XCTAssertEqual(error as? ProviderError, .awaitingClientRefresh) }
    }

    func testMalformedRotatedFieldsAreJournaledButNeverWrittenBackOrRefreshedAgain() async throws {
        for bad: Any in [NSNull(), "", "synthetic\ninvalid"] {
            let fixture = try OAuthFileFixture(claude())
            let original = try Data(contentsOf: fixture.url)
            let keychain = OAuthFakeKeychain()
            let response = try oauthData(["access_token": "synthetic-new-access", "refresh_token": bad, "expires_in": 3_600])
            let location = CredentialLocation.file(fixture.url.path)
            let value = try await OAuthCredentialCoordinator().credential(kind: .claude, location: location, now: now,
                read: { Data() }, keychain: keychain) { _ in response }
            XCTAssertEqual(access(value), "synthetic-new-access")
            XCTAssertEqual(try Data(contentsOf: fixture.url), original)
            let replay = try await OAuthCredentialCoordinator().credential(kind: .claude, location: location, forceRefresh: true, now: now,
                read: { Data() }, keychain: keychain) { _ in XCTFail("Malformed grant must remain in recovery"); throw ProviderError.unavailable }
            XCTAssertEqual(access(replay), "synthetic-new-access")
            XCTAssertEqual(keychain.savedRecovery.count, 1)
        }
    }

    func testMissingClaudeExpiryKeepsRotationInRecoveryWithoutChangingOfficialCredential() async throws {
        let fixture = try OAuthFileFixture(claude())
        let original = try Data(contentsOf: fixture.url)
        let keychain = OAuthFakeKeychain()
        let value = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
            read: { Data() }, keychain: keychain) { _ in try oauthData(["access_token": "synthetic-new-access", "refresh_token": "synthetic-new-refresh"]) }
        XCTAssertEqual(access(value), "synthetic-new-access")
        XCTAssertEqual(try Data(contentsOf: fixture.url), original)
        XCTAssertEqual(keychain.savedRecovery.count, 1)
    }

    func testDeletionFailureKeepsGrantUntilCleanupSucceedsWithoutAnotherExchange() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        keychain.rejectsRecoveryDeletes = true
        let response = try rotated
        let location = CredentialLocation.file(fixture.url.path)
        _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: location, now: now,
            read: { Data() }, keychain: keychain) { _ in response }
        XCTAssertEqual(keychain.savedRecovery.count, 1)
        keychain.rejectsRecoveryDeletes = false
        _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: location, forceRefresh: true, now: now.addingTimeInterval(9_000),
            read: { Data() }, keychain: keychain) { _ in XCTFail("Cleanup must precede any next exchange"); throw ProviderError.unavailable }
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testCanonicalRecoveryKeySeparatesProvidersButSharesLocationAliases() throws {
        let fixture = try OAuthFileFixture(claude())
        let alias = fixture.directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: ".")
        let location = CredentialLocation.file(fixture.url.path)
        XCTAssertEqual(OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: location),
                       OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: .file(alias.appendingPathComponent("auth.json").path)))
        XCTAssertNotEqual(OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: location),
                          OAuthCredentialCoordinator.recoveryAccount(kind: .codex, location: location))
        XCTAssertNotEqual(OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: .keychain(service: "synthetic-service", account: nil)),
                          OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: .keychain(service: "synthetic-service", account: "")))
    }

    func testSharedFileProvidersRefreshOwnSectionsAfterPeerWrite() async throws {
        var both = claude()
        both["tokens"] = ["access_token": try jwt(expiresIn: -1), "refresh_token": "synthetic-codex-refresh"]
        let fixture = try OAuthFileFixture(both)
        let keychain = OAuthFakeKeychain()
        let coordinator = OAuthCredentialCoordinator()
        let instant = now
        let fetch: @Sendable (ProviderKind) async throws -> [String: Any] = { kind in
            try await coordinator.credential(kind: kind, location: .file(fixture.url.path), now: instant, read: { Data() }, keychain: keychain) { request in
                try await Task.sleep(nanoseconds: 10_000_000)
                let provider = request.url?.host == "auth.openai.com" ? "codex" : "claude"
                return try oauthData(["access_token": "synthetic-\(provider)-access", "refresh_token": "synthetic-\(provider)-next", "expires_in": 3_600])
            }
        }
        async let claudeValue = fetch(.claude)
        async let codexValue = fetch(.codex)
        let values = try await [claudeValue, codexValue]
        XCTAssertEqual(access(values[0]), "synthetic-claude-access")
        XCTAssertEqual((values[1]["tokens"] as? [String: Any])?["access_token"] as? String, "synthetic-codex-access")
        let stored = try oauthObject(Data(contentsOf: fixture.url))
        XCTAssertEqual(access(stored), "synthetic-claude-access")
        XCTAssertEqual((stored["tokens"] as? [String: Any])?["refresh_token"] as? String, "synthetic-codex-next")
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testImmediateReplacementCheckRejectsIdenticalBytesWithNewInodeOrMtime() throws {
        for inodeChange in [true, false] {
            let fixture = try OAuthFileFixture(claude())
            let snapshot = try CredentialFileSnapshot.read(fixture.url.path)
            do {
                try CredentialFileReplacement.replace(Data("synthetic-proposed".utf8), at: fixture.url.path, original: snapshot) {
                    if inodeChange {
                        try snapshot.data.write(to: fixture.url, options: .atomic)
                    } else {
                        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: fixture.url.path)
                    }
                }
                XCTFail("Same bytes with a changed file version must not be overwritten")
            } catch CredentialWriteError.changed(let current) { XCTAssertEqual(current, snapshot.data) }
            XCTAssertEqual(try Data(contentsOf: fixture.url), snapshot.data)
        }
    }

    func testReplacementPreservesOwnerGroupModeACLAndExtendedAttributes() async throws {
        let fixture = try OAuthFileFixture(claude(), mode: 0o640)
        var acl = acl_init(1)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        var entry: acl_entry_t?
        XCTAssertEqual(acl_create_entry(&acl, &entry), 0)
        let allowed = try XCTUnwrap(entry)
        XCTAssertEqual(acl_set_tag_type(allowed, ACL_EXTENDED_ALLOW), 0)
        var uuid = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!.uuid
        XCTAssertEqual(withUnsafePointer(to: &uuid) { acl_set_qualifier(allowed, $0) }, 0)
        var permissions: acl_permset_t?
        XCTAssertEqual(acl_get_permset(allowed, &permissions), 0)
        XCTAssertEqual(acl_add_perm(try XCTUnwrap(permissions), ACL_READ_DATA), 0)
        XCTAssertEqual(acl_set_file(fixture.url.path, ACL_TYPE_EXTENDED, try XCTUnwrap(acl)), 0)
        var groups = [gid_t](repeating: 0, count: max(0, Int(getgroups(0, nil))))
        if !groups.isEmpty {
            let count = groups.withUnsafeMutableBufferPointer { getgroups(Int32($0.count), $0.baseAddress) }
            XCTAssertGreaterThanOrEqual(count, 0)
            let initial = try CredentialFileSnapshot.read(fixture.url.path)
            if let alternate = groups.first(where: { $0 != initial.info.st_gid }) {
                XCTAssertEqual(chown(fixture.url.path, getuid(), alternate), 0)
            }
        }
        let attribute = Data("synthetic-attribute".utf8)
        XCTAssertEqual(attribute.withUnsafeBytes { setxattr(fixture.url.path, "wang.robby.tokenbar.synthetic", $0.baseAddress, $0.count, 0, 0) }, 0)
        let before = try CredentialFileSnapshot.read(fixture.url.path)
        XCTAssertFalse(before.acl.isEmpty)
        let response = try rotated
        _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
            read: { Data() }, keychain: OAuthFakeKeychain()) { _ in
                let preflight = try CredentialFileSnapshot.read(fixture.url.path)
                XCTAssertEqual(preflight.data, before.data, "Preflight must really replace identical current bytes")
                XCTAssertNotEqual(preflight.info.st_ino, before.info.st_ino)
                XCTAssertTrue(preflight.sameMetadata(before))
                return response
            }
        let after = try CredentialFileSnapshot.read(fixture.url.path)
        XCTAssertTrue(after.sameMetadata(before))
        var bytes = [UInt8](repeating: 0, count: attribute.count)
        let count = getxattr(fixture.url.path, "wang.robby.tokenbar.synthetic", &bytes, bytes.count, 0, 0)
        XCTAssertEqual(count, attribute.count)
        XCTAssertEqual(Data(bytes), attribute)
    }

    func testDefinitiveHTTPInvalidGrantClearsPreparedJournal() async throws {
        let fixture = try OAuthFileFixture(claude())
        let keychain = OAuthFakeKeychain()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthRejectedExchangeProtocol.self]
        do {
            _ = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .file(fixture.url.path), now: now,
                read: { Data() }, keychain: keychain) { request in
                    try await BoundedHTTPReader(configuration: configuration).read(request)
                }
            XCTFail("Expected definitive authentication rejection")
        } catch { XCTAssertEqual(error as? ProviderError, .needsAuth) }
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testKeychainPreflightSkipsNoOpIfDataChangedSinceOriginalRead() async throws {
        let old = try oauthData(claude())
        var official = claude(expiresIn: 7_200)
        official["claudeAiOauth"] = ["accessToken": "synthetic-official-access", "refreshToken": "synthetic-third-refresh"]
        let keychain = OAuthFakeKeychain(data: try oauthData(official))
        let reader = OAuthOriginalThenCurrent(original: old, keychain: keychain)
        let value = try await OAuthCredentialCoordinator().credential(kind: .claude, location: .keychain(service: "synthetic-service", account: nil), now: now,
            read: { try reader.read() }, keychain: keychain) { _ in XCTFail("Official data changed before preflight"); throw ProviderError.unavailable }
        XCTAssertEqual(access(value), "synthetic-official-access")
        XCTAssertEqual(keychain.updates, 0)
        XCTAssertTrue(keychain.savedRecovery.isEmpty)
    }

    func testProviderUsageReadsUseRecoveredAccessWhileFileWriteIsBlocked() async throws {
        let fixture = try OAuthFileFixture(claude())
        defer { try? permissions(0o700, fixture.directory) }
        let response = try rotated
        let instant = now
        let keychain = OAuthFakeKeychain()
        let client = ProviderClient(now: { instant }, credentialKeychain: keychain, httpReader: { request in
            if request.httpMethod == "POST" {
                try self.permissions(0o500, fixture.directory)
                return response
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-new-access")
            return Data(#"{"five_hour":{"utilization":12}}"#.utf8)
        })
        let value = try await client.fetch(AccountConfig(provider: .claude, name: "Synthetic", method: .localFile, location: fixture.url.path))
        XCTAssertEqual(value.status, .connected)
        XCTAssertEqual(value.windows.first?.remainingPercent, 88)
        XCTAssertEqual(keychain.savedRecovery.count, 1)
        XCTAssertEqual(refresh(try oauthObject(Data(contentsOf: fixture.url))), "synthetic-old-refresh")
    }

    private func claude(expiresIn: TimeInterval = -1) -> [String: Any] {
        ["claudeAiOauth": ["accessToken": "synthetic-old-access", "refreshToken": "synthetic-old-refresh", "expiresAt": now.addingTimeInterval(expiresIn).timeIntervalSince1970 * 1_000]]
    }
    private func access(_ value: [String: Any]) -> String? { (value["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String }
    private func refresh(_ value: [String: Any]) -> String? { (value["claudeAiOauth"] as? [String: Any])?["refreshToken"] as? String }
    private func permissions(_ mode: Int, _ url: URL) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    private func jwt(expiresIn: TimeInterval) throws -> String {
        let payload = try oauthData(["exp": now.addingTimeInterval(expiresIn).timeIntervalSince1970]).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "synthetic." + payload + ".signature"
    }
}


private final class OAuthCleanupGate: CredentialKeychain, @unchecked Sendable {
    let base = OAuthFakeKeychain()
    let release = DispatchSemaphore(value: 0)
    let started: XCTestExpectation
    init(started: XCTestExpectation) { self.started = started }
    func read(service: String, account: String?) throws -> Data { try base.read(service: service, account: account) }
    func update(_ data: Data, replacing original: Data, service: String, account: String?) throws {
        try base.update(data, replacing: original, service: service, account: account)
    }
    func readRecovery(account: String) throws -> Data? { try base.readRecovery(account: account) }
    func saveRecovery(_ data: Data, account: String) throws { try base.saveRecovery(data, account: account) }
    func recoveryRecords() throws -> [String: Data] { try base.recoveryRecords() }
    func deleteRecovery(account: String) throws {
        started.fulfill()
        guard release.wait(timeout: .now() + 5) == .success else { throw ProviderError.unavailable }
        try base.deleteRecovery(account: account)
    }
}

private final class OAuthOriginalThenCurrent: @unchecked Sendable {
    private let lock = NSLock()
    private var original: Data?
    let keychain: OAuthFakeKeychain
    init(original: Data, keychain: OAuthFakeKeychain) { self.original = original; self.keychain = keychain }
    func read() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if let original { self.original = nil; return original }
        return try keychain.read(service: "synthetic-service", account: nil)
    }
}

private final class OAuthRejectedExchangeProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let client, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil) else { return }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(#"{"error":"invalid_grant"}"#.utf8))
        client.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
