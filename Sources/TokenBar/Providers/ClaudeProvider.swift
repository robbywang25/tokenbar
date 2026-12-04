import Foundation
import TokenBarWidgetShared

struct ClaudeProvider: QuotaProvider {
    static let kind: ProviderKind = .claude
    let client: ProviderClient

    func fetch(_ config: AccountConfig, range: QuotaHistoryRange) async throws -> AccountReading {
        guard case .claude(let location) = try config.connection else { throw ProviderError.invalidConfiguration }
        var auth = try await client.credential(location, kind: Self.kind)
        var token = try accessToken(auth)
        let data: Data
        do { data = try await usage(token) }
        catch ProviderError.unauthorized {
            auth = try await client.credential(location, kind: Self.kind, forceRefresh: true, rejectedToken: token)
            token = try accessToken(auth)
            do { data = try await usage(token) }
            catch ProviderError.unauthorized { throw ProviderError.needsAuth }
        }
        var reading = try ProviderClient.parseClaude(data, at: client.now())
        let oauth = (auth["claudeAiOauth"] as? [String: Any]) ?? auth
        let profile = auth["oauthAccount"] as? [String: Any]
        if reading.email == nil {
            let candidate = (profile?["emailAddress"] as? String)
                ?? (profile?["email"] as? String)
                ?? (oauth["emailAddress"] as? String)
                ?? (oauth["email"] as? String)
            reading.email = AccountEmail.validated(candidate)
        }
        let accountID = ProviderClient.identifier(oauth["accountUuid"]) ?? ProviderClient.identifier(profile?["accountUuid"]) ?? ProviderClient.jwtSubject(token)
        reading.identityKey = accountID.map { AccountIdentity.verifiedKey(provider: "claude", accountID: $0) }
            ?? AccountIdentity.locationKey(provider: "claude", location: location.identityLocation)
        return reading
    }

    private func accessToken(_ auth: [String: Any]) throws -> String {
        let oauth = (auth["claudeAiOauth"] as? [String: Any]) ?? auth
        guard let token = ProviderClient.secret(oauth["accessToken"]) else { throw ProviderError.needsAuth }
        return token
    }

    private func usage(_ token: String) async throws -> Data {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6.0"
        return try await client.get("https://api.anthropic.com/api/oauth/usage", headers: ["Authorization": "Bearer \(token)", "anthropic-beta": "oauth-2025-04-20", "User-Agent": "TokenBar/\(version)"])
    }
}

extension ProviderClient {
    static func parseClaude(_ data: Data, at now: Date) throws -> AccountReading {
        let object = try object(data)
        var windows: [QuotaWindow] = []
        for id in ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "seven_day_oauth_apps"] {
            guard let value = object[id] as? [String: Any] else { continue }
            let reset = date(value["resets_at"])
            windows.append(QuotaWindow(id: id, label: label(id), remainingPercent: 100 - (try percentage(value["utilization"])), resetsAt: reset, startsAt: start(reset, seconds: id == "five_hour" ? 18_000 : 604_800)))
        }
        guard !windows.isEmpty else { throw ProviderError.invalidData }
        return AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: windows)
    }

}
