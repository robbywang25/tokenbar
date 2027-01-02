import Foundation
import TokenBarWidgetShared

struct CodexProvider: QuotaProvider {
    static let kind: ProviderKind = .codex
    let client: ProviderClient

    func fetch(_ config: AccountConfig, range: QuotaHistoryRange) async throws -> AccountReading {
        guard case .codex(let location) = try config.connection else { throw ProviderError.invalidConfiguration }
        var auth = try await client.credential(location, kind: Self.kind)
        var token = try accessToken(auth)
        let data: Data
        do { data = try await usage(auth, token: token) }
        catch ProviderError.unauthorized {
            auth = try await client.credential(location, kind: Self.kind, forceRefresh: true, rejectedToken: token)
            token = try accessToken(auth)
            do { data = try await usage(auth, token: token) }
            catch ProviderError.unauthorized { throw ProviderError.needsAuth }
        }
        let tokens = auth["tokens"] as? [String: Any]
        let accountID = ProviderClient.identifier(tokens?["account_id"])
        let object = try ProviderClient.object(data)
        if let expected = accountID, let actual = ProviderClient.identifier(object["account_id"]), expected != actual { throw ProviderError.invalidData }
        var reading = try ProviderClient.parseCodex(data, at: client.now())
        let stableID = ProviderClient.identifier(object["account_id"]) ?? accountID ?? ProviderClient.jwtSubject(token)
        reading.identityKey = stableID.map { AccountIdentity.verifiedKey(provider: "codex", accountID: $0) }
            ?? AccountIdentity.locationKey(provider: "codex", location: location.identityLocation)
        // Optional card metadata must not discard a valid quota response.
        let cardKey = reading.identityKey ?? location.identityLocation
        if let available = reading.resetCardsAvailable,
           await client.codexCardDetails.shouldFetch(cardKey, available: available, at: client.now()),
           let details = try? await client.get("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits", headers: headers(auth, token: token)),
           let detailObject = try? ProviderClient.object(details),
           let count = ProviderClient.resetCardCount(detailObject["available_count"]),
           let cards = detailObject["credits"] as? [[String: Any]] {
            reading.resetCardsAvailable = count
            reading.resetCards = ProviderClient.cards(cards)
            await client.codexCardDetails.record(cardKey, at: client.now())
        }
        return reading
    }

    private func accessToken(_ auth: [String: Any]) throws -> String {
        guard let tokens = auth["tokens"] as? [String: Any], let token = ProviderClient.secret(tokens["access_token"]) else { throw ProviderError.needsAuth }
        return token
    }

    private func headers(_ auth: [String: Any], token: String) -> [String: String] {
        var headers = ["Authorization": "Bearer \(token)", "OAI-App-Brand": "codex"]
        if let tokens = auth["tokens"] as? [String: Any], let accountID = ProviderClient.identifier(tokens["account_id"]) {
            headers["ChatGPT-Account-ID"] = accountID
        }
        return headers
    }

    private func usage(_ auth: [String: Any], token: String) async throws -> Data {
        try await client.get("https://chatgpt.com/backend-api/wham/usage", headers: headers(auth, token: token))
    }
}

extension ProviderClient {
    static func parseCodex(_ data: Data, at now: Date) throws -> AccountReading {
        let object = try object(data)
        var result = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now)
        func add(_ value: Any?, prefix: String = "", group: String = "default", model: String? = nil) throws {
            guard let rate = value as? [String: Any] else { return }
            for (name, key) in [("primary", "primary_window"), ("secondary", "secondary_window")] {
                guard let window = rate[key] as? [String: Any] else { continue }
                let remaining = try remainingPercent(used: window["used_percent"])
                let seconds = number(window["limit_window_seconds"])
                let reset = date(window["reset_at"])
                result.windows.append(QuotaWindow(id: prefix + name, label: label(name, seconds: seconds), remainingPercent: remaining, resetsAt: reset, startsAt: start(reset, seconds: seconds), group: group, model: model))
            }
        }
        try add(object["rate_limit"])
        if let additional = object["additional_rate_limits"] as? [[String: Any]] {
            guard additional.count <= 24 else { throw ProviderError.invalidData }
            for (index, item) in additional.enumerated() {
                try add(item["rate_limit"], prefix: "additional-\(index + 1)-", group: item["limit_name"] as? String == "gpt-reserve" ? "reserve" : "additional", model: identifier(item["normal_model_slug"]))
            }
        }
        try add(object["code_review_rate_limit"], prefix: "code-review-", group: "code-review")
        guard !result.windows.isEmpty else { throw ProviderError.invalidData }
        let ordinary = object["rate_limit"] as? [String: Any]
        let credit = object["credits"] as? [String: Any]
        let spendControl = object["spend_control"] as? [String: Any]
        let reserve = (object["additional_rate_limits"] as? [[String: Any]])?.first { $0["limit_name"] as? String == "gpt-reserve" }
        let reserveLimit = reserve?["rate_limit"] as? [String: Any]
        result.codexUsageStage = CodexUsageStage(defaultAllowed: boolean(ordinary?["allowed"]),
            pointsAllowed: pointsPermission(hasCredits: boolean(credit?["has_credits"]),
                overageReached: boolean(credit?["overage_limit_reached"]), spendReached: boolean(spendControl?["reached"])),
            reserveAllowed: boolean(reserveLimit?["allowed"]))
        applyCredits(object["credits"], to: &result)
        applyResetCards(object["rate_limit_reset_credits"], to: &result)
        result.email = safeEmail(object["email"])
        return result
    }

    static func pointsPermission(hasCredits: Bool?, overageReached: Bool?, spendReached: Bool?) -> Bool? {
        if hasCredits == false || overageReached == true || spendReached == true { return false }
        if hasCredits == true && overageReached == false && spendReached == false { return true }
        return nil
    }

}

actor CodexCardDetails {
    private var checked: [String: Date] = [:]
    func shouldFetch(_ key: String, available: Int, at now: Date) -> Bool {
        available > 0 || checked[key].map { now.timeIntervalSince($0) >= 300 } == true
    }
    func record(_ key: String, at now: Date) { checked[key] = now }
}
