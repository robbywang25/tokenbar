import Foundation
import TokenBarWidgetShared

struct SnapshotProvider: QuotaProvider {
    static let kind: ProviderKind = .snapshot
    let client: ProviderClient

    func fetch(_ config: AccountConfig, range: QuotaHistoryRange) async throws -> AccountReading {
        let (data, source) = try await snapshotDocument(config)
        let root = try ProviderClient.object(data)
        let now = client.now()
        let reading = try ProviderClient.parseSnapshot(object: root, sourceAccountID: config.sourceAccountID, source: source, at: now)
        return try await rangedReading(reading, catalog: selectedCatalog(reading, config: config, root: root),
            config: config, root: root, source: source, range: range)
    }

    private func selectedCatalog(_ reading: AccountReading, config: AccountConfig, root: [String: Any]) -> SnapshotCatalog? {
        let row = (root["accounts"] as? [[String: Any]])?.first(where: {
            config.sourceAccountID.isEmpty || ProviderClient.accountID($0) == config.sourceAccountID
        }) ?? root
        guard let id = ProviderClient.accountID(row) else { return nil }
        return SnapshotCatalog(entries: [.init(id: id, serviceLabel: config.displayService, reading: reading)])
    }

    func rangedReading(_ reading: AccountReading, catalog: @autoclosure () -> SnapshotCatalog?,
                       config: AccountConfig, root: [String: Any], source: String,
                       range: QuotaHistoryRange) async throws -> AccountReading {
        // Hourly reads already contain their history; do not prepare a catalog or rescan accounts.
        guard range != .hour else { return reading }
        guard let selected = catalog() else { return reading }
        return try await rangedHistory(selected, config: config, root: root, source: source, range: range).entries[0].reading
    }

    func fetchCatalog(_ config: AccountConfig, range: QuotaHistoryRange = .hour) async throws -> SnapshotCatalog {
        guard config.provider == .snapshot else { throw ProviderError.invalidConfiguration }
        let (data, source) = try await snapshotDocument(config)
        let root = try ProviderClient.object(data)
        let catalog = try SnapshotCatalog.parse(object: root, source: source, at: client.now())
        return try await rangedHistory(catalog, config: config, root: root, source: source, range: range)
    }

    func rangedHistory(_ catalog: SnapshotCatalog, config: AccountConfig, root: [String: Any], source: String,
                               range: QuotaHistoryRange) async throws -> SnapshotCatalog {
        guard range != .hour,
              (root["historyRange"] as? String ?? "1h") == "1h",
              (root["historyRanges"] as? [String])?.contains(range.rawValue) == true,
              [.snapshotFile, .snapshotSSH].contains(config.method) else { return catalog }
        // Only an explicit capability enables a fixed sibling. No payload can
        // choose an arbitrary path, URL, or command. Current balances stay in
        // the primary document; the sibling supplies matching history only.
        var sibling = config
        sibling.location += ".range-" + range.rawValue + ".json"
        if config.method == .snapshotFile {
            for file in [config.location, sibling.location] {
                let url = URL(fileURLWithPath: NSString(string: file).expandingTildeInPath)
                guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return catalog }
            }
        }
        guard let (historyData, _) = try? await snapshotDocument(sibling),
              let historyRoot = try? ProviderClient.object(historyData), historyRoot["historyRange"] as? String == range.rawValue,
              let history = try? SnapshotCatalog.parse(object: historyRoot, source: source, at: client.now()) else { return catalog }
        return catalog.mergingHistory(history, range: range)
    }

    func snapshotDocument(_ config: AccountConfig) async throws -> (Data, String) {
        switch try config.connection {
        case .snapshotFile(let path):
            return (try ProviderClient.readFile(path), SnapshotSource.locationKey(config))
        case .snapshotURL(let url):
            var headers: [String: String] = [:]
            if let data = try? client.credentialReader(CredentialStore.serviceName, config.id.uuidString),
               let raw = String(data: data, encoding: .utf8), let token = ProviderClient.secret(raw) {
                headers["Authorization"] = "Bearer \(token)"
            }
            do {
                let data = try await client.get(url.absoluteString, headers: headers)
                return (data, url.absoluteString)
            } catch ProviderError.unauthorized { throw ProviderError.needsAuth }
        case .snapshotSSH(let host, let path, let sudo):
            let arguments = try ProviderClient.buildSSHArguments(host: host, path: path, useSudo: sudo)
            let source = "ssh:\(config.sshHost ?? ""):\(config.location)"
            let cacheKey = source + (config.sshUseSudo == true ? ":sudo" : ":user")
            let reader = client.sshReader
            let data = try await SnapshotSourceCache.shared.read(key: cacheKey) {
                try await reader(arguments)
            }
            return (data, source)
        default: throw ProviderError.invalidConfiguration
        }
    }

}

extension ProviderClient {
    /// Source timestamps survive parsing; reopening a stale file never refreshes its age.
    static func parseSnapshot(_ data: Data, sourceAccountID: String = "", source: String = "snapshot", at now: Date) throws -> AccountReading {
        try parseSnapshot(object: try object(data), sourceAccountID: sourceAccountID, source: source, at: now)
    }

    static func parseSnapshot(object root: [String: Any], sourceAccountID: String = "", source: String = "snapshot", at now: Date) throws -> AccountReading {
        if let version = root["schemaVersion"], number(version) != 1 { throw ProviderError.invalidData }
        let account: [String: Any]
        if let accounts = root["accounts"] as? [[String: Any]] {
            guard accounts.count <= 1_000 else { throw ProviderError.invalidData }
            let matches = sourceAccountID.isEmpty ? accounts : accounts.filter { ($0["id"] as? String) == sourceAccountID }
            guard matches.count == 1, let match = matches.first else { throw ProviderError.invalidConfiguration }
            account = match
        } else {
            guard sourceAccountID.isEmpty || accountID(root) == sourceAccountID else { throw ProviderError.invalidConfiguration }
            account = root
        }
        return try parseSnapshotRow(
            account,
            collectedAt: root["collectedAt"],
            hasCollectedAt: root.keys.contains("collectedAt"),
            sourceAccountID: sourceAccountID,
            source: source,
            at: now
        )
    }

    static func parseSnapshotRow(_ account: [String: Any], collectedAt: Any?, hasCollectedAt: Bool,
                                 sourceAccountID: String = "", source: String = "snapshot", at now: Date) throws -> AccountReading {
        let statuses: [String: ReadingStatus] = ["connected": .connected, "stale": .stale, "needsAuth": .needsAuth, "needs_auth": .needsAuth, "unavailable": .unavailable, "notConfigured": .notConfigured, "not_configured": .notConfigured, "unsupported": .unsupported]
        guard let rawStatus = account["status"] as? String, let status = statuses[rawStatus] else { throw ProviderError.invalidData }
        let rawObserved = account["lastSuccessAt"]
        let observed = date(rawObserved)
        // Only absent/null success times may fall back to a document timestamp.
        // An explicitly malformed timestamp cannot turn an untrusted balance fresh.
        if let rawObserved, !(rawObserved is NSNull), observed == nil { throw ProviderError.invalidData }
        let documentCollected = hasCollectedAt ? date(collectedAt) : nil
        let checked = date(account["checkedAt"]) ?? documentCollected ?? observed ?? now
        var result = AccountReading(status: status, checkedAt: checked, lastSuccessAt: observed)
        let orderID = accountID(account) ?? sourceAccountID
        let orderProvider = AccountDisplayOrder.providerKey(product: account["product"] as? String,
            provider: account["provider"] as? String ?? account["serviceLabel"] as? String, sourceID: orderID)
        result.displayOrder = AccountDisplayOrder.parse(account["displayOrder"], providerKey: orderProvider, sourceID: orderID)
        if let category = account["category"] as? String, ["coding", "chat", "api"].contains(category) {
            result.category = category
        }
        result.unsubscribed = boolean(account["unsubscribed"])
        if let rawPriority = account["widgetPriority"] as? String, let priority = TokenWidgetPriority(rawValue: rawPriority) {
            result.widgetPriority = priority
        }
        result.calendarEligible = boolean(account["calendarEligible"])
        if let ren = account["renewal"] as? [String: Any],
           let renStatus = ren["status"] as? String,
           ["active", "trial", "included", "internal", "canceled", "free"].contains(renStatus) {
            let nextDate = (ren["nextDate"] as? String).flatMap {
                $0.range(of: "\\A20\\d{2}-\\d{2}-\\d{2}\\z", options: .regularExpression) != nil ? $0 : nil
            }
            result.renewal = TokenRenewalSummary(status: renStatus, autoRenew: boolean(ren["autoRenew"]), nextDate: nextDate)
        }
        if account.keys.contains("sourceCollectedAt") {
            result.sourceCollectedAtPresent = true
            result.sourceCollectedAt = date(account["sourceCollectedAt"])
        } else if hasCollectedAt {
            result.sourceCollectedAtPresent = true
            result.sourceCollectedAt = documentCollected
        }
        if let items = account["windows"] {
            guard let windows = items as? [[String: Any]], windows.count <= 64 else { throw ProviderError.invalidData }
            result.windows = try windows.enumerated().map { try snapshotWindow($0.element, index: $0.offset) }
            guard Set(result.windows.map(\.id)).count == result.windows.count else { throw ProviderError.invalidData }
        }
        // Additive and optional: a bad history list cannot reject an otherwise valid balance.
        result.resetHistory = snapshotResetHistory(account["resetHistory"], at: now)
        if let epoch = account["resetHistoryIdentity"] as? String, let uuid = UUID(uuidString: epoch) {
            result.resetHistoryIdentity = uuid.uuidString.lowercased()
        }
        applyCredits(account["credits"], to: &result)
        applyResetCards(account["resetCredits"], to: &result)
        if let product = account["product"] as? String, ProviderCatalog.shared.supportsReportedResetCards(product: product) {
            result.reportedResetCards = ReportedResetCards.parse(account["reportedResetCredits"])
        }
        if account["product"] as? String == "codex", status == .connected {
            // The account's source timestamp dates these permissions. A new envelope can hold an old reading.
            let route = date(account["sourceCollectedAt"]) == nil ? nil : account["usageRoute"] as? [String: Any]
            result.codexUsageStage = CodexUsageStage(defaultAllowed: boolean(route?["defaultAllowed"]),
                pointsAllowed: boolean(route?["pointsAllowed"]), reserveAllowed: boolean(route?["reserveAllowed"]))
        }
        let hasQuota = !result.windows.isEmpty || result.credits != nil || result.unlimitedCredits || result.resetCardsAvailable != nil
        if result.lastSuccessAt == nil && (status == .connected || (status == .stale && hasQuota)) {
            result.lastSuccessAt = documentCollected
        }
        if let product = account["product"] as? String,
           product.range(of: "\\A[a-z][a-z0-9_-]{0,63}\\z", options: .regularExpression) != nil { result.product = product }
        if [.connected, .stale].contains(status) {
            result.usageMetrics = UsageMetric.parse(account["usageMetrics"], checkedAt: checked, lastSuccessAt: result.lastSuccessAt)
        }
        if status == .connected, !hasQuota, !result.hasUsageMetrics, result.reportedResetCards == nil { throw ProviderError.invalidData }
        let profile = account["profile"] as? [String: Any]
        result.name = safeName(profile?["name"])
        result.email = safeEmail(profile?["email"])
        let subscription = account["subscription"] as? [String: Any]
        result.planName = safePlanName(subscription?["planName"])
        if result.planName != nil, let multiplier = nonnegativeInteger(subscription?["planMultiplier"]),
           [5, 10, 20, 25, 50].contains(multiplier) {
            result.planMultiplier = multiplier
        }
        if let reason = account["reason"] as? String,
           ["connected", "stale", "needs_auth", "unavailable", "not_configured", "unsupported", "expired", "network_error", "invalid_data", "duplicate", "pooled", "rate_limited", "reset_passed", "no_usage_data", "unsupported_client"].contains(reason) {
            result.reason = reason
        }
        if result.reason == "rate_limited" { result.retryAt = date(account["retryAt"]) }
        if let identityValue = account["identity"] as? [String: Any], let provider = identifier(identityValue["provider"]), let id = identifier(identityValue["accountID"]) {
            result.identityKey = AccountIdentity.verifiedKey(provider: provider, accountID: id)
        } else {
            result.identityKey = AccountIdentity.locationKey(provider: "snapshot", location: source + "\u{0}" + (accountID(account) ?? sourceAccountID))
        }
        if status == .connected && !result.isFresh(at: now) {
            result.status = .stale
            if result.reason == nil || result.reason == "connected" {
                result.reason = result.visibleWindows.contains(where: { ($0.resetsAt ?? .distantFuture) <= now }) ? "reset_passed" : "stale"
            }
        }
        let reason = result.reason
        switch result.status {
        case .connected: result.detail = ""
        case .stale: result.detail = "来源读数已过期，等待数据源更新。"
        case .needsAuth: result.detail = ProviderError.needsAuth.message
        case .awaitingClientRefresh: result.detail = ProviderError.awaitingClientRefresh.message
        case .invalidConfiguration: result.detail = ProviderError.invalidConfiguration.message
        case .unavailable:
            result.detail = reason == "pooled" ? "此账号使用共享额度，来源未提供独立余量。" : reason == "unsupported" ? ProviderError.unsupported.message : ProviderError.unavailable.message
        case .notConfigured:
            result.detail = reason == "duplicate" ? ProviderError.duplicate.message : reason == "unsupported" ? ProviderError.unsupported.message : "尚未配置此账号的独立额度来源。"
        case .unsupported: result.detail = ProviderError.unsupported.message
        }
        // Reason messages are a fixed projection, including when historical
        // quota data is retained. Never copy an upstream detail/error body.
        switch reason {
        case "no_usage_data": result.detail = "来源未提供用量数据，当前额度未知。"
        case "unsupported_client": result.detail = "官方已停止支持此采集客户端。"
        case "rate_limited": result.detail = "平台暂时限流，等待重试。"
        case "reset_passed": result.detail = "已到平台提供的刷新时间，等待新读数确认。"
        case "invalid_data": result.detail = ProviderError.invalidData.message
        case "network_error":
            result.detail = result.lastSuccessAt != nil && hasQuota ? "额度来源暂时无法连接，显示上次成功读数。" : "额度来源暂时无法连接。"
        case "expired": result.detail = ProviderError.needsAuth.message
        default: break
        }
        return result
    }

    static func snapshotWindow(_ value: [String: Any], index: Int) throws -> QuotaWindow {
        let unlimited = boolean(value["unlimited"]) == true
        var percent = unlimited || value["remainingPercent"] == nil || value["remainingPercent"] is NSNull ? nil : try percentage(value["remainingPercent"])
        func optionalAmount(_ key: String) throws -> Double? {
            guard let raw = value[key], !(raw is NSNull) else { return nil }
            guard let amount = number(raw), amount >= 0, amount <= 9_007_199_254_740_991 else { throw ProviderError.invalidData }
            return amount
        }
        let remaining = unlimited ? nil : try optionalAmount("remaining"), limit = unlimited ? nil : try optionalAmount("limit")
        if let remaining, let limit, remaining > limit { throw ProviderError.invalidData }
        if percent == nil, let remaining, let limit, limit > 0 {
            percent = remainingPercent(remaining: remaining, limit: limit)
        }
        guard percent != nil || remaining != nil || unlimited else { throw ProviderError.invalidData }
        let id = identifier(value["id"]) ?? "window-\(index + 1)"
        let group = value["quotaGroup"] as? String ?? value["group"] as? String ?? "default"
        guard ["default", "reserve", "code-review", "additional"].contains(group) else { throw ProviderError.invalidData }
        let unit = value["unit"] as? String ?? "percent"
        guard ["percent", "tokens", "requests", "messages", "credits", "USD"].contains(unit) else { throw ProviderError.invalidData }
        return QuotaWindow(id: id, label: safeName(value["label"]) ?? label(id, seconds: number(value["windowSeconds"])), remainingPercent: percent, remaining: remaining, limit: limit, unit: unit, resetsAt: date(value["resetsAt"]), startsAt: date(value["startsAt"]), group: group, model: identifier(value["model"]), unlimited: unlimited,
            usageTrend: group != "reserve" && !unlimited && unit == "percent" ? QuotaUsageTrend.parse(value["usageTrend"]) : nil)
    }

    /// Imports observed past resets only. Reserve, future dates, and malformed entries are skipped.
    /// More than 10,000 entries, or a value that is not an array, drops the field instead of current balances.
    static func snapshotResetHistory(_ raw: Any?, at now: Date) -> [QuotaResetRecord]? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let items = raw as? [Any], items.count <= 10_000 else { return nil }
        var records: [QuotaResetRecord] = []
        var seen = Set<QuotaResetRecord.DedupeKey>()
        for case let item as [String: Any] in items {
            guard let id = identifier(item["id"]), let label = safeName(item["label"]) else { continue }
            let group = item["quotaGroup"] as? String ?? item["group"] as? String ?? "default"
            guard ["default", "code-review", "additional"].contains(group) else { continue }
            let model: String?
            if let rawModel = item["model"], !(rawModel is NSNull) {
                guard let parsed = identifier(rawModel) else { continue }
                model = parsed
            } else { model = nil }
            guard let resetsAt = date(item["resetsAt"]), resetsAt <= now else { continue }
            let record = QuotaResetRecord(id: id, label: label, group: group, model: model, resetsAt: resetsAt)
            guard QuotaResetRecord.isStorable(record), seen.insert(record.dedupeKey).inserted else { continue }
            records.append(record)
        }
        return records
    }

}
