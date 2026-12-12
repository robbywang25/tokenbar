import AppKit
import Foundation
import XCTest
@testable import TokenBar

final class GodRetryAfterTests: XCTestCase {
    @MainActor
    func testSyncTimeoutAfterCommitIsRecoveredFromReadbackWithoutResubmission() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        let last = workspace.lastSynced
        workspace.store.updateRefreshInterval(120)
        var writes = 0
        GodRetryURLProtocol.handler = { request in
            let result = backend.respond(request)
            if request.httpMethod == "PATCH" {
                writes += 1
                throw URLError(.timedOut)
            }
            return result
        }
        await workspace.synchronize()
        XCTAssertEqual(workspace.syncMessage, GodError.timedOut.localizedDescription)
        XCTAssertGreaterThan(workspace.pendingRecordCount, 0)
        XCTAssertEqual(workspace.lastSynced, last)
        let retry = try XCTUnwrap(workspace.syncRetryAt)
        workspace.now = { retry }
        await workspace.synchronize()
        XCTAssertNil(workspace.syncMessage)
        XCTAssertEqual(workspace.lastSynced, retry)
        XCTAssertEqual(workspace.pendingRecordCount, 0)
        XCTAssertEqual(writes, 1)
    }

    func testGodHTTPPreservesRetryDeadlineForDeltaAndHTTPDate() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GodRetryURLProtocol.self]
        let http = GodHTTP(configuration: configuration)
        let date = Date().addingTimeInterval(900)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        defer { GodRetryURLProtocol.handler = nil }
        for (status, value) in [(429, "120"), (503, formatter.string(from: date))] {
            GodRetryURLProtocol.handler = { _ in (status, Data("{}".utf8), ["Retry-After": value]) }
            let before = Date()
            let response = try await http.send(URLRequest(url: URL(string: "https://synthetic.invalid/quota")!))
            XCTAssertEqual(response.status, status)
            let deadline = try XCTUnwrap(response.retryAt)
            if status == 429 {
                XCTAssertGreaterThanOrEqual(deadline.timeIntervalSince(before), 120)
                XCTAssertLessThan(deadline.timeIntervalSinceNow, 121)
            } else {
                XCTAssertEqual(deadline.timeIntervalSince1970, floor(date.timeIntervalSince1970), accuracy: 0.1)
            }
        }
        GodRetryURLProtocol.handler = { _ in (429, Data("{}".utf8), ["Retry-After": "invalid"]) }
        let invalid = try await http.send(URLRequest(url: URL(string: "https://synthetic.invalid/quota")!))
        XCTAssertNil(invalid.retryAt)
    }

    @MainActor
    func testGodQuotaRetryAfterDelaysTheSourceFor429And503() async throws {
        for status in [429, 503] {
            let backend = GodRetryBackend()
            GodRetryURLProtocol.handler = { backend.respond($0) }
            let fixture = try GodRetryFixture()
            defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
            let workspace = fixture.workspace()
            defer { workspace.stop() }
            await workspace.authentication.restore()
            let store = workspace.store
            let account = try XCTUnwrap(store.accounts.first)
            let source = try XCTUnwrap(store.snapshotSources.first { $0.id == CloudQuotaSource.godID })
            backend.quotaStatus = status
            if status == 429 { backend.retryAfter = "900" }
            else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                backend.retryAfter = formatter.string(from: Date().addingTimeInterval(900))
            }
            await store.refreshScheduler.refresh(bypassBackoff: true)
            let key = store.refreshScheduler.refreshSourceKey(source)
            let delay = try XCTUnwrap(store.refreshScheduler.backoff.remaining(key, at: store.now))
            XCTAssertGreaterThanOrEqual(delay, 898)
            XCTAssertLessThanOrEqual(delay, 900)
            XCTAssertEqual(store.refreshScheduler.backoff.entries[key]?.failures, 1)
            XCTAssertNil(store.refreshScheduler.backoff.entries[store.refreshScheduler.refreshSourceKey(account)])
            let requests = backend.quotaRequests
            await store.refreshScheduler.refresh(bypassBackoff: false)
            XCTAssertEqual(backend.quotaRequests, requests)
        }
    }
    @MainActor
    func testUnchangedGodSyncJournalDoesNotWriteAgain() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        await workspace.synchronize()
        let before = workspace.journalWriteCount
        XCTAssertGreaterThan(before, 0)
        await workspace.synchronize()
        await workspace.synchronize()
        XCTAssertEqual(workspace.journalWriteCount - before, 0)
        workspace.store.menuBarPresenter.setShowsAgentPrefix(!workspace.store.showsAgentPrefix)
        await workspace.synchronize()
        XCTAssertGreaterThan(workspace.journalWriteCount, before)
    }

    @MainActor
    func testGodSyncFailureBackoffCapsResetsAndHonorsRetryAfter() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        var instant = Date()
        workspace.now = { instant }
        backend.syncStatus = 503
        for delay in [15.0, 30, 60, 120, 240, 300, 300] {
            let before = backend.syncRequests
            await workspace.synchronize()
            XCTAssertEqual(workspace.syncRetryAt?.timeIntervalSince(instant), delay)
            await workspace.synchronize()
            XCTAssertEqual(backend.syncRequests - before, 1)
            instant = instant.addingTimeInterval(delay)
        }
        backend.syncStatus = 200
        await workspace.synchronize()
        XCTAssertEqual(workspace.syncFailures, 0)
        XCTAssertNil(workspace.syncRetryAt)
        backend.syncStatus = 429
        backend.retryAfter = "900"
        instant = Date()
        await workspace.synchronize()
        let retry = try XCTUnwrap(workspace.syncRetryAt)
        XCTAssertGreaterThanOrEqual(retry.timeIntervalSince(instant), 898)
        XCTAssertEqual(workspace.syncFailures, 1)
    }

    @MainActor
    func testFourSyncConflictsDoNotAdvanceLastSyncedAndKeepPendingEdits() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        let previous = try XCTUnwrap(workspace.lastSynced)
        workspace.now = { previous.addingTimeInterval(60) }
        workspace.store.menuBarPresenter.setShowsAgentPrefix(!workspace.store.showsAgentPrefix)
        backend.patchConflicts = 4
        let reads = backend.syncReads
        await workspace.synchronize()
        XCTAssertEqual(backend.syncReads - reads, 4)
        XCTAssertEqual(workspace.lastSynced, previous)
        XCTAssertEqual(workspace.syncFailures, 1)
        let retry = try XCTUnwrap(workspace.syncRetryAt)
        workspace.now = { retry }
        let requests = backend.syncRequests
        await workspace.synchronize()
        XCTAssertEqual(backend.syncRequests - requests, 2, "The unacknowledged patch must still be sent")
        XCTAssertEqual(workspace.lastSynced, retry)
        XCTAssertEqual(workspace.syncFailures, 0)
    }

    @MainActor
    func testRetryAfterFromConflictDoesNotLeakIntoNextSyncTransportFailure() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        let instant = Date()
        workspace.now = { instant }
        workspace.store.menuBarPresenter.setShowsAgentPrefix(!workspace.store.showsAgentPrefix)
        var requests = 0
        GodRetryURLProtocol.handler = { request in
            guard request.url?.path == "/api/tokenbar/v1/sync" else { return backend.respond(request) }
            requests += 1
            if requests == 1 { return backend.respond(request) }
            if requests == 2 { return (409, Data("{}".utf8), ["Retry-After": "900"]) }
            throw URLError(.notConnectedToInternet)
        }
        await workspace.synchronize()
        XCTAssertEqual(requests, 3)
        XCTAssertEqual(try XCTUnwrap(workspace.syncRetryAt).timeIntervalSince(instant), 15, accuracy: 0.1)
    }

    @MainActor
    func testGodWakeNotificationsSynchronizeOnlyOnceAfterSleep() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace(startTimers: true)
        defer { workspace.stop() }
        await workspace.store.initialRestoreTask?.value
        await workspace.store.refreshScheduler.refresh()
        XCTAssertNotNil(workspace.lastSynced)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            center.post(name: name, object: nil)
        }
        try await Task.sleep(nanoseconds: 10_000_000)
        let before = backend.syncReads
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.post(name: name, object: nil)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(backend.syncReads - before, 1)
    }

    @MainActor
    func testGodUnauthorizedRenewsTokenAndRetriesOnlyOnce() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        let before = backend.sessionRequests
        backend.sessionRejections = 1
        let response = try await workspace.authentication.request(path: "/session")
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(backend.sessionRequests - before, 2)
        XCTAssertEqual(backend.renewalRequests, 1)
        backend.sessionRejections = 2
        do {
            _ = try await workspace.authentication.request(path: "/session")
            XCTFail("The second rejection must require login")
        } catch { XCTAssertEqual(error as? GodError, .signedOut) }
        XCTAssertEqual(backend.sessionRequests - before, 4)
        XCTAssertEqual(backend.renewalRequests, 2)
    }

    @MainActor
    func testRenewalReusesDiscoveryWithinTTLAndFetchesAfterExpiry() async throws {
        let backend = GodRetryBackend()
        GodRetryURLProtocol.handler = { backend.respond($0) }
        let fixture = try GodRetryFixture()
        defer { fixture.remove(); GodRetryURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        var instant = Date()
        workspace.authentication.now = { instant }
        for _ in 0..<2 {
            backend.sessionRejections = 1
            _ = try await workspace.authentication.request(path: "/session")
        }
        XCTAssertEqual(backend.discoveryRequests, 1)
        XCTAssertEqual(backend.renewalRequests, 2)
        instant = instant.addingTimeInterval(3_600)
        backend.sessionRejections = 1
        _ = try await workspace.authentication.request(path: "/session")
        XCTAssertEqual(backend.discoveryRequests, 2)
        XCTAssertEqual(backend.renewalRequests, 3)
    }

}

private final class GodRetryFixture {
    static let owner = "11111111-1111-4111-8111-111111111111"
    static let configuration = GodConfiguration(schemaVersion: 1, issuer: GodIssuerPolicy.legacy,
        clientID: "tokenbar-macos", audience: "https://synthetic.invalid/api/tokenbar/v1",
        apiURL: "https://synthetic.invalid/api/tokenbar/v1", scopes: ["openid", "offline_access", "god.tokenbar.read", "god.tokenbar.sync"],
        authentication: "device_authorization", switchSyncDefault: true)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "GodRetryFixture." + UUID().uuidString
    var tokenBytes: Data?
    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(GodConnection(origin: "https://synthetic.invalid")).write(to: root.appendingPathComponent("god-connection.json"))
        tokenBytes = try JSONEncoder().encode(GodToken(accessToken: "synthetic-access", refreshToken: "synthetic-refresh",
            expiresAt: Date().addingTimeInterval(300), configuration: Self.configuration,
            user: GodUser(id: Self.owner, label: "Fixture user", quotaAccess: true)))
    }
    @MainActor func workspace(startTimers: Bool = false) -> GodWorkspace {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [GodRetryURLProtocol.self]
        let storage = GodSessionStorage(read: { _ in guard let data = self.tokenBytes else { throw GodError.signedOut }; return data },
            write: { data, _ in self.tokenBytes = data }, delete: { _ in self.tokenBytes = nil })
        return GodWorkspace(directory: root, defaults: UserDefaults(suiteName: suite)!, http: GodHTTP(configuration: session), storage: storage, startTimers: startTimers)
    }
    func remove() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        let identity = GodAuthentication.digest(Self.configuration.apiURL + "\n" + Self.owner)
        let profile = root.appendingPathComponent("GodProfiles").appendingPathComponent(identity)
        let preferences = "wang.robby.tokenbar.god." + GodAuthentication.digest(profile.path)
        UserDefaults(suiteName: preferences)?.removePersistentDomain(forName: preferences)
        try? FileManager.default.removeItem(at: root)
    }
}

private final class GodRetryBackend: @unchecked Sendable {
    private let lock = NSLock()
    var syncStatus = 200
    var patchConflicts = 0
    var syncRequests = 0
    var syncReads = 0
    var sessionRequests = 0
    var sessionRejections = 0
    var discoveryRequests = 0
    var renewalRequests = 0
    var quotaStatus = 200
    var retryAfter: String?
    private(set) var quotaRequests = 0
    private var document = GodSyncDocument()
    func respond(_ request: URLRequest) -> (Int, Data, [String: String]) {
        lock.lock(); defer { lock.unlock() }
        func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
        switch request.url?.path {
        case "/.well-known/openid-configuration":
            discoveryRequests += 1
            let issuer = GodRetryFixture.configuration.issuer
            return (200, json(["issuer": issuer,
                "grant_types_supported": ["urn:ietf:params:oauth:grant-type:device_code"],
                "token_endpoint_auth_methods_supported": ["none"],
                "device_authorization_endpoint": issuer + "/api/oidc/device-authorization",
                "token_endpoint": issuer + "/api/oidc/token", "revocation_endpoint": issuer + "/api/oidc/revocation"]), [:])
        case "/api/oidc/token":
            renewalRequests += 1
            return (200, json(["access_token": "synthetic-access-next", "refresh_token": "synthetic-refresh-next", "expires_in": 300, "token_type": "Bearer"]), [:])
        case "/api/tokenbar/v1/session":
            sessionRequests += 1
            if sessionRejections > 0 { sessionRejections -= 1; return (401, Data("{}".utf8), [:]) }
            return (200, json(["schemaVersion": 1, "user": ["id": GodRetryFixture.owner, "label": "Fixture user", "quotaAccess": true]]), [:])
        case "/api/tokenbar/v1/quotas":
            quotaRequests += 1
            if quotaStatus != 200 { return (quotaStatus, Data("{}".utf8), retryAfter.map { ["Retry-After": $0] } ?? [:]) }
            let now = Date().timeIntervalSince1970
            return (200, json(["schemaVersion": 1, "collectedAt": now, "accounts": [["id": "synthetic-account", "status": "connected", "lastSuccessAt": now,
                "windows": [["id": "week", "label": "每周", "remainingPercent": 70]]]]]), [:])
        case "/api/tokenbar/v1/sync":
            syncRequests += 1
            if request.httpMethod != "PATCH" { syncReads += 1 }
            if syncStatus != 200 { return (syncStatus, Data("{}".utf8), retryAfter.map { ["Retry-After": $0] } ?? [:]) }
            if request.httpMethod == "PATCH" {
                if patchConflicts > 0 { patchConflicts -= 1; return (409, Data("{}".utf8), [:]) }
                var body = request.httpBody ?? Data()
                if let stream = request.httpBodyStream {
                    stream.open(); defer { stream.close() }
                    var bytes = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&bytes, maxLength: bytes.count)
                        if count <= 0 { break }
                        body.append(bytes, count: count)
                    }
                }
                let patch = try! JSONDecoder().decode(GodSyncPatch.self, from: body)
                for operation in patch.operations { document.records[operation.key] = operation.value }
                document.revision += 1
            }
            return (200, try! JSONEncoder().encode(document), [:])
        default: return (404, Data("{}".utf8), [:])
        }
    }
}

private final class GodRetryURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data, [String: String]))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)); return }
        do {
            let (status, data, headers) = try handler(request)
            let fields = headers.merging(["Content-Type": "application/json"]) { old, _ in old }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: fields)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
