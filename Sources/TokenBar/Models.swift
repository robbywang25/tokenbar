import Foundation
import TokenBarWidgetShared

enum ProviderKind: String, Codable, CaseIterable, Identifiable {
    case codex, claude, grok, snapshot
    var id: String { rawValue }
    var title: String { ProviderDisplayMetadata.native(kind: rawValue).title }
    var symbol: String { ProviderDisplayMetadata.native(kind: rawValue).symbol }
    var defaultPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        switch self { case .codex: return home + "/.codex/auth.json"; case .claude: return home + "/.claude/.credentials.json"; case .grok: return home + "/.grok/bin/grok"; case .snapshot: return "" }
    }
}

enum ConnectionMethod: String, Codable, CaseIterable, Identifiable {
    case localFile, keychain, grokCLI, snapshotFile, snapshotURL, snapshotSSH
    var id: String { rawValue }
}

struct AccountConfig: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var provider: ProviderKind
    var name: String
    var method: ConnectionMethod
    var location: String
    var sourceAccountID: String = ""
    var enabled: Bool = true
    var sshHost: String? = nil
    var sshUseSudo: Bool? = nil
    var serviceLabel: String? = nil
    // The connection (including an optional Bearer) belongs to the source,
    // while each discovered account retains its own stable UI/cache identity.
    var snapshotSourceID: UUID? = nil
    var cloudAccountID: String? = nil
    var displayOrder: AccountDisplayOrder? = nil
    var displayService: String { serviceLabel ?? provider.title }

    var isCodexService: Bool {
        provider == .codex || menuAgentPrefix == "Codex" || menuAgentPrefix.hasPrefix("Codex ")
    }

    func isCoding(reading: AccountReading?) -> Bool {
        if let category = reading?.category { return category == "coding" }
        return ProviderCatalog.shared.isCoding(product: reading?.product, sourceID: sourceAccountID,
                                               serviceLabel: displayService)
    }

    var menuAgentPrefix: String {
        ProviderCatalog.shared.displayPrefix(kind: provider.rawValue, serviceLabel: serviceLabel)
    }

    enum CodingKeys: String, CodingKey {
        case id, provider, name, method, location, sourceAccountID, enabled, sshHost, sshUseSudo
        case serviceLabel, snapshotSourceID, cloudAccountID, displayOrder
    }

}

enum MenuMetricKind: String, Codable {
    case credits
}

struct ExpiryNotice: Identifiable, Equatable {
    let id: String
    let accountName: String
    let serviceLabel: String
    let windowLabel: String
    let remainingPercent: Double
    let resetsAt: Date
}

/// Labels only: remembered choices survive a failed quota read without retaining
/// a percentage that could be mistaken for a current balance.
struct MenuQuotaMetric: Codable, Identifiable, Equatable {
    var accountID: UUID
    var windowID: String
    var accountName: String
    var windowLabel: String
    var group: String
    // Optional for compatibility with preferences saved before credits selection.
    var kind: MenuMetricKind? = nil
    var isVisibleInUI: Bool { group != "reserve" }
    var id: String {
        kind == .credits ? accountID.uuidString + "#credits" : Self.selectionID(accountID: accountID, windowID: windowID)
    }

    static func selectionID(accountID: UUID, windowID: String) -> String {
        accountID.uuidString + "/" + windowID
    }
}

enum ReadingStatus: String, Codable {
    case connected, stale, needsAuth, awaitingClientRefresh, unavailable, notConfigured, invalidConfiguration, unsupported
    var title: String {
        switch self { case .connected: return "已连接"; case .stale: return "待更新"; case .needsAuth: return "需要登录"; case .awaitingClientRefresh: return "等待客户端续期"; case .unavailable: return "暂时不可用"; case .notConfigured: return "未接入"; case .invalidConfiguration: return "连接配置无效"; case .unsupported: return "暂无独立额度" }
    }
}

struct QuotaWindow: Codable, Identifiable, Equatable {
    var id: String
    var label: String
    var remainingPercent: Double?
    var remaining: Double? = nil
    var limit: Double? = nil
    var unit: String = "percent"
    var resetsAt: Date? = nil
    var startsAt: Date? = nil
    var group: String = "default"
    var model: String? = nil
    var unlimited: Bool = false
    // Read-side history supplied for this exact window, never the legacy primary stream.
    var usageTrend: QuotaUsageTrend? = nil
    // Preserve Reserve in the source/cache while excluding it from presentation.
    var isVisibleInUI: Bool { group != "reserve" }
    var title: String {
        let prefix = group == "reserve" ? "Reserve" : group == "code-review" ? "代码审查" : group == "additional" ? "附加" : ""
        return prefix.isEmpty ? label : "\(prefix) · \(label)"
    }
    var displayValue: String {
        if unlimited { return "不限量" }
        if let remainingPercent, remainingPercent.isFinite, (0...100).contains(remainingPercent) {
            if remainingPercent > 0 && remainingPercent < 0.1 { return "<0.1%" }
            let value = remainingPercent == 0 ? 0 : remainingPercent
            return value.formatted(.number.precision(.fractionLength(0...1))) + "%"
        }
        if let remaining, remaining.isFinite, remaining >= 0 {
            let value = remaining == 0 ? 0 : remaining
            return value.formatted(.number.precision(.fractionLength(0...2))) + " " + unit
        }
        return "未提供"
    }
    func alert(at now: Date, resetHours: Int = 24, resetMinimumPercent: Int = 20) -> String? {
        guard isVisibleInUI, !unlimited, let start = startsAt, let reset = resetsAt, reset > now, let percent = remainingPercent else { return nil }
        let duration = reset.timeIntervalSince(start), elapsed = now.timeIntervalSince(start)
        guard duration >= 86400, elapsed >= min(86400, duration / 4), elapsed >= 0 else { return nil }
        if reset.timeIntervalSince(now) <= Double(resetHours) * 3600 && percent >= Double(resetMinimumPercent) {
            return "即将重置"
        }
        return 100 - percent < elapsed / duration * 100 - 10 ? "使用偏慢" : nil
    }
}

extension QuotaWindow {
    enum CodingKeys: String, CodingKey {
        case id, label, remainingPercent, remaining, limit, unit, resetsAt, startsAt, group, model, unlimited, usageTrend
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        label = try values.decode(String.self, forKey: .label)
        remainingPercent = try values.decodeIfPresent(Double.self, forKey: .remainingPercent)
        remaining = try values.decodeIfPresent(Double.self, forKey: .remaining)
        limit = try values.decodeIfPresent(Double.self, forKey: .limit)
        unit = try values.decode(String.self, forKey: .unit)
        resetsAt = try values.decodeIfPresent(Date.self, forKey: .resetsAt)
        startsAt = try values.decodeIfPresent(Date.self, forKey: .startsAt)
        group = try values.decode(String.self, forKey: .group)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        unlimited = try values.decode(Bool.self, forKey: .unlimited)
        // Optional history must not reject a usable quota or quarantine its cache file.
        usageTrend = try? values.decode(QuotaUsageTrend.self, forKey: .usageTrend)
    }
}

/// One observed reset instant. Balances, credentials, and account names do not belong here.
struct QuotaResetRecord: Codable, Equatable {
    var id: String
    var label: String
    var group: String
    var model: String? = nil
    var resetsAt: Date
    // Optional for older reset-history files; retain a declared cycle for calendar filtering.
    var startsAt: Date? = nil

    var windowKey: WindowKey { WindowKey(id: id, group: group, model: model) }
    var dedupeKey: DedupeKey { DedupeKey(id: id, group: group, model: model, resetsAt: resetsAt) }

    struct WindowKey: Hashable {
        var id: String
        var group: String
        var model: String?
    }

    struct DedupeKey: Hashable {
        var id: String
        var group: String
        var model: String?
        var resetsAt: Date
    }

    static func isStorable(_ record: QuotaResetRecord) -> Bool {
        guard ResetCalendarInstant.isValid(record.resetsAt),
              (1...256).contains(record.id.count),
              record.id.range(of: "^[A-Za-z0-9._:@+/-]+$", options: .regularExpression) != nil,
              (1...80).contains(record.label.count),
              record.label.rangeOfCharacter(from: .controlCharacters) == nil,
              ["default", "code-review", "additional"].contains(record.group) else { return false }
        if let model = record.model {
            guard (1...256).contains(model.count), model.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        }
        if let startsAt = record.startsAt {
            guard ResetCalendarInstant.isValid(startsAt), startsAt < record.resetsAt else { return false }
        }
        return true
    }
}

extension QuotaResetRecord {
    init?(window: QuotaWindow) {
        guard let resetsAt = window.resetsAt else { return nil }
        self.init(id: window.id, label: window.label, group: window.group, model: window.model, resetsAt: resetsAt,
                  startsAt: window.startsAt.flatMap { ResetCalendarInstant.isValid($0) && $0 < resetsAt ? $0 : nil })
        guard Self.isStorable(self) else { return nil }
    }
}

struct ResetCard: Codable, Equatable {
    var status: String
    var expiresAt: Date?
    var startsAt: Date? = nil
    var grantedAt: Date? = nil
    var resetType: String? = nil
}

struct TokenRenewalSummary: Codable, Equatable, Sendable {
    var status: String
    var autoRenew: Bool? = nil
    var nextDate: String? = nil
}

enum CodexUsageStage: String, Codable {
    case plan, points, reserve, exhausted, unconfirmed

    init(defaultAllowed: Bool?, pointsAllowed: Bool?, reserveAllowed: Bool?) {
        guard let defaultAllowed else { self = .unconfirmed; return }
        if defaultAllowed { self = .plan; return }
        guard let pointsAllowed else { self = .unconfirmed; return }
        if pointsAllowed { self = .points; return }
        guard let reserveAllowed else { self = .unconfirmed; return }
        self = reserveAllowed ? .reserve : .exhausted
    }

    var title: String {
        switch self {
        case .plan: return "套餐可用"
        case .points: return "预计使用 Points"
        case .reserve: return "套餐和 Points 均不可用"
        case .exhausted: return "无可用路径"
        case .unconfirmed: return "使用路径待确认"
        }
    }
}

struct AccountReading: Codable, Equatable {
    var status: ReadingStatus
    var awaitingClientRefreshSince: Date? = nil
    var checkedAt: Date
    var lastSuccessAt: Date?
    var windows: [QuotaWindow] = []
    var credits: Double? = nil
    var unlimitedCredits: Bool = false
    var resetCardsAvailable: Int? = nil
    var resetCards: [ResetCard] = []
    var name: String? = nil
    var email: String? = nil
    var detail: String = ""
    // Hash only; used to reject duplicate identities. Never persist a credential.
    var identityKey: String? = nil
    // Optional fields keep existing locally cached readings decodable.
    var planName: String? = nil
    var planMultiplier: Int? = nil
    var sourceCollectedAt: Date? = nil
    // A present-but-null/invalid source timestamp must not become a fresh legacy read.
    var sourceCollectedAtPresent: Bool? = nil
    var reason: String? = nil
    var retryAt: Date? = nil
    // Past resets supplied by a source. Never an input to windows, freshness, menus, widgets, or alerts.
    var resetHistory: [QuotaResetRecord]? = nil
    var resetHistoryIdentity: String? = nil
    var product: String? = nil
    var displayOrder: AccountDisplayOrder? = nil
    // Server-driven token catalog metadata (additive; optional for older producers).
    var category: String? = nil
    var unsubscribed: Bool? = nil
    var widgetPriority: TokenWidgetPriority? = nil
    var calendarEligible: Bool? = nil
    var renewal: TokenRenewalSummary? = nil
    // Used requests/tokens in a measured interval, never a remaining allowance.
    var usageMetrics: [UsageMetric]? = nil
    // Dated observations remain separate from native balances and sync records.
    var reportedResetCards: ReportedResetCards? = nil
    // Permission at sample time. Neither percentage nor balance proves a route is available.
    var codexUsageStage: CodexUsageStage? = nil

    var visibleWindows: [QuotaWindow] { windows.filter(\.isVisibleInUI) }
    var hasVisibleSupplementalQuota: Bool { credits != nil || unlimitedCredits || resetCardsAvailable != nil }
    var hasVisibleQuota: Bool { !visibleWindows.isEmpty || hasVisibleSupplementalQuota }
    var hasUsageMetrics: Bool { usageMetrics?.isEmpty == false }

    var observationTime: Date? {
        guard var earliest = lastSuccessAt else { return nil }
        if let sourceCollectedAt, sourceCollectedAt < earliest { earliest = sourceCollectedAt }
        if let usageMetrics {
            for metric in usageMetrics where metric.observedAt < earliest { earliest = metric.observedAt }
        }
        return earliest
    }

    /// A later fetch can replay an older snapshot. For historical selection, check
    /// every supplied clock before taking the minimum, without imposing a TTL.
    func trustedObservation(at now: Date) -> Date? {
        let latest = now.addingTimeInterval(FreshnessLevel.futureTolerance)
        func valid(_ date: Date) -> Bool {
            date.timeIntervalSince1970 >= 1_577_836_800 && date <= latest
        }
        guard let lastSuccessAt, valid(lastSuccessAt),
              sourceCollectedAtPresent != true || sourceCollectedAt != nil,
              sourceCollectedAt.map(valid) != false,
              usageMetrics?.allSatisfy({ valid($0.observedAt) }) != false else { return nil }
        return observationTime
    }

    var freshnessDeadline: Date? {
        FreshnessLevel.deadline(observedAt: lastSuccessAt, sourceObservedAt: sourceCollectedAt,
            sourceTimeRequired: sourceCollectedAtPresent == true, additionalObservations: (usageMetrics ?? []).map(\.observedAt),
            resetsAt: visibleWindows.compactMap(\.resetsAt))
    }

    func freshnessLevel(at now: Date, historical: Bool = false) -> FreshnessLevel {
        FreshnessLevel.classify(isConnected: status == .connected, observedAt: lastSuccessAt, at: now,
            sourceObservedAt: sourceCollectedAt, sourceTimeRequired: sourceCollectedAtPresent == true,
            additionalObservations: (usageMetrics ?? []).map(\.observedAt), resetsAt: visibleWindows.compactMap(\.resetsAt),
            historical: historical)
    }

    func isFresh(at now: Date) -> Bool { freshnessLevel(at: now) == .fresh }
    func displayStatus(at now: Date) -> ReadingStatus {
        status == .connected && !isFresh(at: now) ? .stale : status
    }

    func retainingClientRefreshReading(_ previous: AccountReading?) -> AccountReading {
        guard status == .awaitingClientRefresh else { return self }
        let since = previous?.awaitingClientRefreshSince ?? checkedAt
        var result = previous ?? self
        result.checkedAt = checkedAt
        result.awaitingClientRefreshSince = since
        result.status = checkedAt.timeIntervalSince(since) >= 86_400 ? .needsAuth : .awaitingClientRefresh
        result.detail = result.status == .needsAuth ? ProviderError.needsAuth.message : ProviderError.awaitingClientRefresh.message
        result.reason = result.status == .needsAuth ? "needs_auth" : "awaiting_client_refresh"
        return result
    }
}

enum ProviderError: Error, Equatable {
    case rateLimited(retryAfter: TimeInterval?)
    case needsAuth, unauthorized, awaitingClientRefresh, unavailable, invalidData, invalidConfiguration, duplicate, unsupported
    var readingStatus: ReadingStatus {
        switch self {
        case .needsAuth, .unauthorized: return .needsAuth
        case .awaitingClientRefresh: return .awaitingClientRefresh
        case .invalidConfiguration: return .invalidConfiguration
        case .unsupported: return .unsupported
        default: return .unavailable
        }
    }
    var message: String {
        switch self {
        case .awaitingClientRefresh: return "凭据已过期，等待官方客户端续期。"
        case .unauthorized: return ProviderError.needsAuth.message
        case .needsAuth: return "登录已失效或凭据不可用。请在官方客户端重新登录，再点刷新。"
        case .unavailable: return "暂时无法连接数据来源，请检查网络后重试。"
        case .rateLimited: return "来源请求过于频繁，稍后会自动重试。"
        case .invalidData: return "来源未返回可验证的额度数据。"
        case .invalidConfiguration: return "连接配置无效，请重新接入或移除。"
        case .duplicate: return "此账号已接入，不能作为第二份额度重复添加。"
        case .unsupported: return "此来源暂未提供可验证的独立额度。"
        }
    }
}
