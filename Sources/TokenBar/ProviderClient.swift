import Foundation
import TokenBarWidgetShared

/// Dispatches validated accounts to their provider; readers never log payloads.
struct ProviderClient {
    let codexCardDetails = CodexCardDetails()
    static let fallbackVersion = "0"
    static func appVersion(bundle: Bundle = .main) -> String {
        (bundle.infoDictionary?["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackVersion
    }
    let now: () -> Date
    let credentialReader: @Sendable (String, String?) throws -> Data
    let credentialKeychain: any CredentialKeychain
    let sshReader: @Sendable ([String]) async throws -> Data
    let httpReader: @Sendable (URLRequest) async throws -> Data
    static let maximumBytes = 2 * 1_024 * 1_024

    init(sessionConfiguration: URLSessionConfiguration = .ephemeral, now: @escaping () -> Date = Date.init,
         credentialReader: (@Sendable (String, String?) throws -> Data)? = nil,
         credentialKeychain: any CredentialKeychain = SystemCredentialKeychain(),
         httpReader: (@Sendable (URLRequest) async throws -> Data)? = nil,
         sshReader: @escaping @Sendable ([String]) async throws -> Data = { try await SnapshotProcessReader().read(executable: "/usr/bin/ssh", arguments: $0) }) {
        self.now = now
        self.credentialReader = credentialReader ?? { try credentialKeychain.read(service: $0, account: $1) }
        self.credentialKeychain = credentialKeychain
        self.sshReader = sshReader
        if let httpReader {
            self.httpReader = httpReader
        } else {
            let pool = HTTPSessionPool(configuration: sessionConfiguration, requestTimeout: 15, resourceTimeout: 15)
            self.httpReader = { request in try await BoundedHTTPReader(pool: pool).read(request) }
        }
    }

    func fetch(_ config: AccountConfig, range: QuotaHistoryRange = .hour,
               makeProvider: (ProviderKind, ProviderClient) -> any QuotaProvider = { kind, client in
                   switch kind {
                   case .codex: return CodexProvider(client: client)
                   case .claude: return ClaudeProvider(client: client)
                   case .grok: return GrokProvider(client: client)
                   case .snapshot: return SnapshotProvider(client: client)
                   }
               }) async throws -> AccountReading {
        _ = try config.connection
        let provider = makeProvider(config.provider, self)
        return try await provider.fetch(config, range: range)
    }

    func fetchCatalog(_ config: AccountConfig, range: QuotaHistoryRange = .hour) async throws -> SnapshotCatalog {
        guard config.provider == .snapshot else { throw ProviderError.invalidConfiguration }
        _ = try config.connection
        return try await SnapshotProvider(client: self).fetchCatalog(config, range: range)
    }

    func credential(_ location: CredentialLocation, kind: ProviderKind, forceRefresh: Bool = false, rejectedToken: String? = nil) async throws -> [String: Any] {
        let reader = credentialReader
        return try await OAuthCredentialCoordinator.shared.credential(kind: kind, location: location,
            forceRefresh: forceRefresh, rejectedToken: rejectedToken, now: now(), read: {
                switch location {
                case .file(let path): return try Self.readFile(path)
                case .keychain(let service, let account): return try reader(service, account)
                }
            }, keychain: credentialKeychain, http: httpReader)
    }

    func get(_ location: String, headers: [String: String]) async throws -> Data {
        let url = try Self.validatedURL(location)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return try await httpReader(request)
    }
}
