import Foundation
import XCTest
@testable import TokenBar

final class AccountConnectionTests: XCTestCase {
    private let accountID = "E5B84B42-3297-44A8-9A93-16A7F1F34F18"
    private let sourceID = "21956BE8-724F-4274-8555-59C4DA501C56"

    func testEveryLegalLegacyConnectionRoundTripsAllPersistedFields() throws {
        let cases: [(ProviderKind, ConnectionMethod, String, AccountConnection)] = [
            (.codex, .localFile, "/tmp/synthetic-codex.json", .codex(.file("/tmp/synthetic-codex.json"))),
            (.codex, .keychain, "synthetic.codex.service", .codex(.keychain(service: "synthetic.codex.service", account: nil))),
            (.claude, .localFile, "/tmp/synthetic-claude.json", .claude(.file("/tmp/synthetic-claude.json"))),
            (.claude, .keychain, "synthetic.claude.service", .claude(.keychain(service: "synthetic.claude.service", account: nil))),
            (.grok, .grokCLI, "/tmp/synthetic-grok", .grok(cliPath: "/tmp/synthetic-grok")),
            (.snapshot, .snapshotFile, "/tmp/synthetic-snapshot.json", .snapshotFile(path: "/tmp/synthetic-snapshot.json")),
            (.snapshot, .snapshotURL, "https://quota.example.invalid/snapshot.json", .snapshotURL(url: URL(string: "https://quota.example.invalid/snapshot.json")!)),
            (.snapshot, .snapshotSSH, "/srv/synthetic snapshot.json", .snapshotSSH(host: "synthetic-host", path: "/srv/synthetic snapshot.json", sudo: true))
        ]
        for (provider, method, location, expected) in cases {
            var object = fixture(provider: provider, method: method, location: location)
            object["sourceAccountID"] = "synthetic-slot"
            object["enabled"] = false
            object["sshUseSudo"] = true
            object["serviceLabel"] = "Synthetic Service 2"
            object["snapshotSourceID"] = sourceID
            object["cloudAccountID"] = "synthetic-cloud-account"
            object["displayOrder"] = ["version": 1, "providerKey": "other", "providerWeight": 900, "accountWeight": 123]
            let decoded = try decode(object)
            XCTAssertEqual(try decoded.connection, expected)
            XCTAssertEqual(decoded.id.uuidString, accountID)
            XCTAssertEqual(decoded.snapshotSourceID?.uuidString, sourceID)
            XCTAssertFalse(decoded.enabled)
            XCTAssertEqual(try canonicalJSON(JSONEncoder().encode(decoded)), try canonicalJSON(JSONSerialization.data(withJSONObject: object)))
        }
    }

    func testLegacyMissingOptionalFieldsKeepDefaultsAndOriginalLocation() throws {
        var object = fixture(provider: .codex, method: .localFile, location: "~/synthetic-auth.json")
        object.removeValue(forKey: "sourceAccountID")
        object.removeValue(forKey: "enabled")
        object.removeValue(forKey: "sshHost")
        let decoded = try decode(object)
        XCTAssertEqual(decoded.sourceAccountID, "")
        XCTAssertTrue(decoded.enabled)
        XCTAssertNil(decoded.sshHost)
        XCTAssertNil(decoded.sshUseSudo)
        XCTAssertNil(decoded.serviceLabel)
        XCTAssertNil(decoded.snapshotSourceID)
        XCTAssertNil(decoded.cloudAccountID)
        XCTAssertNil(decoded.displayOrder)
        XCTAssertEqual(try decoded.connection, .codex(.file(NSString(string: "~/synthetic-auth.json").expandingTildeInPath)))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertEqual(encoded["location"] as? String, "~/synthetic-auth.json")
        XCTAssertNil(encoded["connection"])
        XCTAssertNil(encoded["sshHost"])
        XCTAssertEqual(try JSONDecoder().decode(AccountConfig.self, from: JSONEncoder().encode(decoded)), decoded)
    }

    func testNullOptionalFieldsDecodeWithoutAddingAnEnumToJSON() throws {
        var object = fixture(provider: .snapshot, method: .snapshotSSH, location: "/srv/synthetic.json")
        for key in ["sshUseSudo", "serviceLabel", "snapshotSourceID", "cloudAccountID", "displayOrder"] { object[key] = NSNull() }
        let decoded = try decode(object)
        XCTAssertEqual(try decoded.connection, .snapshotSSH(host: "synthetic-host", path: "/srv/synthetic.json", sudo: false))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        for key in ["connection", "sshUseSudo", "serviceLabel", "snapshotSourceID", "cloudAccountID", "displayOrder"] { XCTAssertNil(encoded[key]) }
    }

    func testEveryInvalidProviderMethodCombinationDecodesButCannotConnect() {
        for provider in ProviderKind.allCases {
            for method in ConnectionMethod.allCases {
                let allowed: Bool
                switch provider {
                case .codex, .claude: allowed = method == .localFile || method == .keychain
                case .grok: allowed = method == .grokCLI
                case .snapshot: allowed = [.snapshotFile, .snapshotURL, .snapshotSSH].contains(method)
                }
                guard !allowed else { continue }
                let location = method == .snapshotURL ? "https://quota.example.invalid/snapshot.json" : "/tmp/synthetic.json"
                assertInvalid(fixture(provider: provider, method: method, location: location))
            }
        }
    }

    func testUnsafeSnapshotURLsDecodeButCannotConnect() {
        for location in [
            "http://quota.example.invalid/snapshot.json", "file:///tmp/synthetic.json", "/tmp/synthetic.json", "https:///",
            "https://synthetic-user@quota.example.invalid/snapshot.json",
            "https://quota.example.invalid/snapshot.json?synthetic=1",
            "https://quota.example.invalid/snapshot.json#fragment"
        ] {
            assertInvalid(fixture(provider: .snapshot, method: .snapshotURL, location: location))
        }
    }

    func testUnsafeSSHHostsAndPathsDecodeButCannotConnect() {
        for host in ["", "-option", "synthetic user", "synthetic@host", "host\nother", String(repeating: "a", count: 102)] {
            var object = fixture(provider: .snapshot, method: .snapshotSSH, location: "/srv/synthetic.json")
            object["sshHost"] = host
            assertInvalid(object)
        }
        var missingHost = fixture(provider: .snapshot, method: .snapshotSSH, location: "/srv/synthetic.json")
        missingHost.removeValue(forKey: "sshHost")
        assertInvalid(missingHost)
        for path in ["", "relative.json", "~/synthetic.json", "/srv/synthetic\n.json", "/" + String(repeating: "a", count: 4_096)] {
            assertInvalid(fixture(provider: .snapshot, method: .snapshotSSH, location: path))
        }
    }

    func testInvalidLocalAndKeychainLocationsDecodeButCannotConnect() {
        for (provider, method): (ProviderKind, ConnectionMethod) in [(.codex, .localFile), (.claude, .localFile), (.grok, .grokCLI), (.snapshot, .snapshotFile)] {
            for path in ["", "relative.json", "/tmp/synthetic\n.json", "/tmp/synthetic\t.json", "/" + String(repeating: "a", count: 4_096)] {
                assertInvalid(fixture(provider: provider, method: method, location: path))
            }
        }
        for provider in [ProviderKind.codex, .claude] {
            for service in ["", "synthetic\nservice", String(repeating: "a", count: 1_025)] {
                assertInvalid(fixture(provider: provider, method: .keychain, location: service))
            }
        }
    }

    @MainActor
    func testAccountsFileWithInvalidEntryPreservesEveryAccountAndReportsConfigurationStatus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBarInvalidConnection-" + UUID().uuidString)
        let suite = "TokenBar.InvalidConnection." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let snapshot = directory.appendingPathComponent("snapshot.json")
        let data = try JSONSerialization.data(withJSONObject: ["status": "connected", "lastSuccessAt": Date().timeIntervalSince1970,
            "windows": [["id": "weekly", "label": "每周", "remainingPercent": 42]]])
        try data.write(to: snapshot)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshot.path)
        let valid = AccountConfig(provider: .snapshot, name: "Synthetic valid", method: .snapshotFile, location: snapshot.path)
        let invalid = AccountConfig(provider: .snapshot, name: "Synthetic invalid", method: .snapshotFile,
            location: directory.appendingPathComponent("invalid\t.json").path)
        let accounts = [valid, invalid]
        let original = try JSONEncoder().encode(accounts)
        let accountsURL = directory.appendingPathComponent("accounts.json")
        try original.write(to: accountsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: accountsURL.path)
        let client = ProviderClient(credentialReader: { _, _ in XCTFail("No credential reads expected"); throw ProviderError.needsAuth }, credentialKeychain: OAuthFakeKeychain(),
            httpReader: { _ in XCTFail("No HTTP requests expected"); throw ProviderError.unavailable })
        let store = AppStore(directory: directory, client: client, startTimers: false, defaults: defaults)
        defer { store.stop() }
        XCTAssertEqual(store.accounts, accounts)
        XCTAssertFalse(store.issues.contains { $0.key == .accountsUnreadable })
        XCTAssertEqual(try Data(contentsOf: accountsURL), original)
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.readings[valid.id]?.status, .connected)
        XCTAssertEqual(store.readings[valid.id]?.windows.first?.remainingPercent, 42)
        XCTAssertEqual(store.readings[invalid.id]?.status, .invalidConfiguration)
        XCTAssertEqual(store.readings[invalid.id]?.detail, "连接配置无效，请重新接入或移除。")
        let reloaded = AppStore(directory: directory, client: client, startTimers: false, defaults: defaults)
        defer { reloaded.stop() }
        XCTAssertEqual(reloaded.accounts.map(\.id), accounts.map(\.id))
        XCTAssertEqual(reloaded.accounts.map(\.location), accounts.map(\.location))
        XCTAssertEqual(reloaded.accounts.last, invalid)
        XCTAssertEqual(reloaded.readings[invalid.id]?.status, .invalidConfiguration)
    }

    private func fixture(provider: ProviderKind, method: ConnectionMethod, location: String) -> [String: Any] {
        ["id": accountID, "provider": provider.rawValue, "name": "Synthetic Account", "method": method.rawValue,
         "location": location, "sourceAccountID": "", "enabled": true, "sshHost": "synthetic-host"]
    }

    private func decode(_ object: [String: Any]) throws -> AccountConfig {
        try JSONDecoder().decode(AccountConfig.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func canonicalJSON(_ data: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)
    }

    private func assertInvalid(_ object: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        do {
            let decoded = try decode(object)
            XCTAssertEqual(decoded.location, object["location"] as? String, file: file, line: line)
            XCTAssertThrowsError(try decoded.connection, file: file, line: line) { error in
                XCTAssertEqual(error as? ProviderError, .invalidConfiguration, file: file, line: line)
            }
        } catch {
            XCTFail("Invalid connection must remain decodable", file: file, line: line)
        }
    }
}
