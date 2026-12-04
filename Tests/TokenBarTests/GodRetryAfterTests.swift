import Foundation
import XCTest
@testable import TokenBar

final class GodRetryAfterTests: XCTestCase {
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
            await store.refresh(bypassBackoff: true)
            let key = store.refreshScheduler.refreshSourceKey(source)
            let delay = try XCTUnwrap(store.refreshBackoff.remaining(key, at: store.now))
            XCTAssertGreaterThanOrEqual(delay, 898)
            XCTAssertLessThanOrEqual(delay, 900)
            XCTAssertEqual(store.refreshBackoff.entries[key]?.failures, 1)
            XCTAssertNil(store.refreshBackoff.entries[store.refreshSourceKey(account)])
            let requests = backend.quotaRequests
            await store.refresh(bypassBackoff: false)
            XCTAssertEqual(backend.quotaRequests, requests)
        }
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
    @MainActor func workspace() -> GodWorkspace {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [GodRetryURLProtocol.self]
        let storage = GodSessionStorage(read: { _ in guard let data = self.tokenBytes else { throw GodError.signedOut }; return data },
            write: { data, _ in self.tokenBytes = data }, delete: { _ in self.tokenBytes = nil })
        return GodWorkspace(directory: root, defaults: UserDefaults(suiteName: suite)!, http: GodHTTP(configuration: session), storage: storage, startTimers: false)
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
    var quotaStatus = 200
    var retryAfter: String?
    private(set) var quotaRequests = 0
    private var document = GodSyncDocument()
    func respond(_ request: URLRequest) -> (Int, Data, [String: String]) {
        lock.lock(); defer { lock.unlock() }
        func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
        switch request.url?.path {
        case "/api/tokenbar/v1/session":
            return (200, json(["schemaVersion": 1, "user": ["id": GodRetryFixture.owner, "label": "Fixture user", "quotaAccess": true]]), [:])
        case "/api/tokenbar/v1/quotas":
            quotaRequests += 1
            if quotaStatus != 200 { return (quotaStatus, Data("{}".utf8), retryAfter.map { ["Retry-After": $0] } ?? [:]) }
            let now = Date().timeIntervalSince1970
            return (200, json(["schemaVersion": 1, "collectedAt": now, "accounts": [["id": "synthetic-account", "status": "connected", "lastSuccessAt": now,
                "windows": [["id": "week", "label": "每周", "remainingPercent": 70]]]]]), [:])
        case "/api/tokenbar/v1/sync":
            if request.httpMethod == "PATCH" {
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
    static var handler: ((URLRequest) -> (Int, Data, [String: String]))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)); return }
        let (status, data, headers) = handler(request)
        let fields = headers.merging(["Content-Type": "application/json"]) { old, _ in old }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: fields)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
