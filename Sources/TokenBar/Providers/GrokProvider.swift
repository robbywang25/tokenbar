import Foundation
import TokenBarWidgetShared

struct GrokProvider: QuotaProvider {
    static let kind: ProviderKind = .grok
    let client: ProviderClient

    func fetch(_ config: AccountConfig, range: QuotaHistoryRange) async throws -> AccountReading {
        guard case .grok(let path) = try config.connection,
              FileManager.default.isExecutableFile(atPath: path) else { throw ProviderError.invalidConfiguration }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let data = try await GrokBillingReader().read(executable: resolved)
        var reading = try ProviderClient.parseGrok(data, at: client.now())
        // ACP billing exposes no confirmed stable account identifier. Every CLI
        // installation uses the same default login, regardless of binary path.
        reading.identityKey = "grok:default-login"
        return reading
    }
}

extension ProviderClient {
    static func parseGrok(_ data: Data, at now: Date) throws -> AccountReading {
        let object = try object(data)
        if let kind = object["kind"] as? String { return try parseGrokAccountUsage(object, kind: kind, at: now) }
        guard let config = object["config"] as? [String: Any] else { throw ProviderError.invalidData }
        let period = config["currentPeriod"] as? [String: Any]
        let kind = period?["type"] as? String
        let id = kind == "USAGE_PERIOD_TYPE_WEEKLY" ? "weekly" : kind == "USAGE_PERIOD_TYPE_DAILY" ? "daily" : "primary"
        let window = QuotaWindow(id: id, label: label(id), remainingPercent: 100 - (try percentage(config["creditUsagePercent"])), resetsAt: date(period?["end"] ?? config["billingPeriodEnd"]), startsAt: date(period?["start"]))
        return AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [window])
    }

    /// Grok CLI 2.x `_x.ai/account/usage`: `{kind, plan, period, usedPercent, resetsAtMs, onDemand}`.
    /// Only `planUsage` carries a personal subscription window; team-managed,
    /// API-key, custom-endpoint and no-data logins have nothing to show here.
    private static func parseGrokAccountUsage(_ object: [String: Any], kind: String, at now: Date) throws -> AccountReading {
        guard kind == "planUsage" else { throw kind == "noBillingData" ? ProviderError.invalidData : ProviderError.unsupported }
        let period = object["period"] as? String
        let id = period == "weekly" ? "weekly" : period == "monthly" ? "monthly" : "primary"
        let resetsAt = date(object["resetsAtMs"])
        let startsAt: Date?
        switch id {
        case "weekly": startsAt = start(resetsAt, seconds: 604_800)
        case "monthly":
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            startsAt = resetsAt.flatMap { calendar.date(byAdding: .month, value: -1, to: $0) }
        default: startsAt = nil
        }
        let window = QuotaWindow(id: id, label: label(id), remainingPercent: 100 - (try percentage(object["usedPercent"])), resetsAt: resetsAt, startsAt: startsAt)
        return AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [window])
    }
}
