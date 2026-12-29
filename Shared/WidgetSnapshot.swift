import Foundation

public enum TokenBarWidgetConstants {
    public static let kind = "TokenBarQuotaWidget"
    public static let deepLink = URL(string: "tokenbar://dashboard")!
    public static let snapshotFilename = "widget-snapshot.json"
    public static let maximumBytes = 128 * 1_024
    public static let maximumAccounts = 30
    public static let maximumDisplayedAccounts = 8
    public static let maximumMetrics = 3
    public static let maximumResetCards = 1_000_000
    public static let rankingGraceInterval: TimeInterval = 3_600
}

public enum TokenWidgetPriority: String, Codable, Equatable, Sendable {
    case pinned, normal, low, hidden

    public var priorityRank: Int {
        switch self {
        case .pinned: return 0
        case .normal: return 1
        case .low: return 2
        case .hidden: return 3
        }
    }

    public func isEligibleForWidget(unsubscribed: Bool?) -> Bool {
        self != .hidden && !(unsubscribed == true && self != .pinned)
    }
}

public enum TokenBarWidgetStatus: String, Codable, Equatable, Sendable {
    case connected, stale, needsAuth, awaitingClientRefresh, unavailable, notConfigured, unsupported

    public var title: String {
        switch self {
        case .connected: return "已连接"
        case .stale: return "待更新"
        case .needsAuth: return "需要登录"
        case .awaitingClientRefresh: return "等待客户端续期"
        case .unavailable: return "暂时不可用"
        case .notConfigured: return "未接入"
        case .unsupported: return "暂无独立额度"
        }
    }
}

public struct TokenBarWidgetSnapshot: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var generatedAt: Date
    public var accounts: [TokenBarWidgetAccount]
    public var totalAccountCount: Int?

    public var accountCount: Int { totalAccountCount ?? accounts.filter(\.isEligibleForWidget).count }

    public init(schemaVersion: Int = 1, generatedAt: Date, accounts: [TokenBarWidgetAccount], totalAccountCount: Int? = nil) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.accounts = accounts
        self.totalAccountCount = totalAccountCount
    }

    public func rankedAccounts(at now: Date) -> [TokenBarWidgetAccount] {
        rankedAccounts(at: now, tier: { $0.rankingTier(at: $1) }, urgency: { $0.rankingUrgency(at: $1) })
    }

    // Keep score evaluation local to each ranking operation.
    func rankedAccounts(at now: Date,
                        tier: (TokenBarWidgetAccount, Date) -> Int,
                        urgency: (TokenBarWidgetAccount, Date) -> QuotaUrgencyAssessment?) -> [TokenBarWidgetAccount] {
        accounts.enumerated().filter { $0.element.isEligibleForWidget }.map { entry in
            (offset: entry.offset, account: entry.element,
             tier: tier(entry.element, now), urgency: urgency(entry.element, now))
        }.sorted { first, second in
            if first.tier != second.tier { return first.tier < second.tier }
            let left = first.urgency, right = second.urgency
            if (left?.level.rank ?? -1) != (right?.level.rank ?? -1) { return (left?.level.rank ?? -1) > (right?.level.rank ?? -1) }
            if (left?.requiredDailyPercent ?? 0) != (right?.requiredDailyPercent ?? 0) { return (left?.requiredDailyPercent ?? 0) > (right?.requiredDailyPercent ?? 0) }
            if let left, let right, left.resetsAt != right.resetsAt { return left.resetsAt < right.resetsAt }
            return first.offset < second.offset
        }.map(\.account)
    }

    /// Multi-account overviews keep widget priority tiers (`pinned -> normal -> low`)
    /// ahead of supplier order and respect the top-8 widget cap.
    /// The single-account widget still uses rankedAccounts for urgent selection.
    public func displayOrderedAccounts() -> [TokenBarWidgetAccount] {
        let eligible = accounts.filter(\.isEligibleForWidget)
        let grouped = Dictionary(grouping: eligible) { ($0.widgetPriority ?? .normal).priorityRank }
        let ordered = grouped.keys.sorted().flatMap { rank in
            AccountDisplayOrder.sorted(grouped[rank] ?? [], order: { account in
                let key = account.displayOrder?.isValid == true ? account.displayOrder!.providerKey :
                    AccountDisplayOrder.providerKey(provider: account.provider)
                return account.displayOrder?.resolved(providerKey: key, sourceID: "") ??
                    AccountDisplayOrder.fallback(providerKey: key, sourceID: "")
            }, stableID: { _ in "" })
        }
        return Array(ordered.prefix(TokenBarWidgetConstants.maximumDisplayedAccounts))
    }

    public func urgencyBoundaryDates(after: Date, before: Date) -> [Date] {
        let dates = accounts.flatMap { account -> [Date] in
            guard account.isFresh(at: after), let window = account.urgencyWindow, let until = account.freshUntil else { return [] }
            return QuotaUrgency.boundaryDates(window: window, after: after, before: before).filter { $0 <= until }
        }
        return Array(Set(dates)).sorted()
    }

    /// Exact deadlines remain scheduled if the host stops or WidgetKit delays
    /// the next read. Equal timestamps are one entry but deduct separate cards.
    public func resetCardBoundaryDates(after: Date) -> [Date] {
        Array(Set(accounts.flatMap { $0.resetCardExpirations ?? [] }.filter { $0 > after })).sorted()
    }
}

public struct TokenBarWidgetAccount: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var email: String?
    public var provider: String
    public var plan: String?
    public var status: TokenBarWidgetStatus
    public var observedAt: Date?
    public var freshUntil: Date?
    public var metrics: [TokenBarWidgetMetric]
    public var resetCards: Int? = nil
    // resetCards is adjusted at generatedAt. These contain only still-future
    // available-card expirations, so each deduction happens exactly once.
    public var resetCardExpirations: [Date]? = nil
    public var urgencyWindow: QuotaUrgencyWindow? = nil
    public var rankingObservedAt: Date? = nil
    // New hosts set this even when the required source time is invalid. Absence
    // identifies a legacy snapshot eligible for the observedAt-only fallback.
    public var rankingObservedAtPresent: Bool? = nil
    public var displayOrder: AccountDisplayOrder? = nil
    public var widgetPriority: TokenWidgetPriority? = nil
    public var unsubscribed: Bool? = nil
    // Earliest real observation; optional so existing App Group files still load.
    public var valueObservedAt: Date? = nil

    public var isEligibleForWidget: Bool {
        (widgetPriority ?? .normal).isEligibleForWidget(unsubscribed: unsubscribed)
    }

    public init(id: UUID, email: String?, provider: String, plan: String?, status: TokenBarWidgetStatus,
                observedAt: Date?, freshUntil: Date?, metrics: [TokenBarWidgetMetric], resetCards: Int? = nil,
                urgencyWindow: QuotaUrgencyWindow? = nil, rankingObservedAt: Date? = nil,
                rankingObservedAtPresent: Bool? = nil, resetCardExpirations: [Date]? = nil, displayOrder: AccountDisplayOrder? = nil,
                widgetPriority: TokenWidgetPriority? = nil, unsubscribed: Bool? = nil, valueObservedAt: Date? = nil) {
        self.id = id
        self.email = email
        self.provider = provider
        self.plan = plan
        self.status = status
        self.observedAt = observedAt
        self.freshUntil = freshUntil
        self.metrics = metrics
        self.resetCards = resetCards
        self.resetCardExpirations = resetCardExpirations
        self.urgencyWindow = urgencyWindow
        self.rankingObservedAt = rankingObservedAt
        self.rankingObservedAtPresent = rankingObservedAtPresent
        self.displayOrder = displayOrder
        self.widgetPriority = widgetPriority
        self.unsubscribed = unsubscribed
        self.valueObservedAt = valueObservedAt
    }

    public func urgency(at now: Date) -> QuotaUrgencyAssessment? {
        guard let urgencyWindow else { return nil }
        return QuotaUrgency.evaluate(window: urgencyWindow, at: now, isFresh: isFresh(at: now))
    }

    private var rankingAnchor: Date? {
        let candidate = rankingObservedAtPresent == true ? rankingObservedAt : rankingObservedAt ?? observedAt
        guard let candidate, let observedAt,
              candidate.timeIntervalSince1970.isFinite, observedAt.timeIntervalSince1970.isFinite,
              (1_577_836_800...4_102_444_800).contains(candidate.timeIntervalSince1970),
              candidate <= observedAt else { return nil }
        // Older hosts recorded the source time without accounting for earlier
        // API samples. A later read cannot extend that sample's ranking grace.
        return min(candidate, valueObservedAt ?? candidate)
    }

    public var rankingExpiresAt: Date? {
        rankingAnchor?.addingTimeInterval(TokenBarWidgetConstants.rankingGraceInterval)
    }

    public func isWithinRankingGrace(at now: Date) -> Bool {
        guard let anchor = rankingAnchor, let expiry = rankingExpiresAt,
              now.timeIntervalSince1970.isFinite, anchor <= now.addingTimeInterval(ObservationClock.futureTolerance) else { return false }
        return now < expiry
    }

    /// Recent observations stay eligible without becoming live data. Unknown
    /// observations follow them; observations at least an hour old go last.
    public func rankingTier(at now: Date) -> Int {
        guard let anchor = rankingAnchor, let expiry = rankingExpiresAt,
              now.timeIntervalSince1970.isFinite, anchor <= now.addingTimeInterval(ObservationClock.futureTolerance) else { return 1 }
        return now < expiry ? 0 : 2
    }

    public func rankingUrgency(at now: Date) -> QuotaUrgencyAssessment? {
        guard isWithinRankingGrace(at: now), let urgencyWindow, let anchor = rankingAnchor else { return nil }
        if isFresh(at: now) { return urgency(at: now) }
        // Freeze historical ranking at a real observation, never at the host's
        // rewrite time or today's clock. UI urgency remains freshness-only.
        return QuotaUrgency.evaluate(window: urgencyWindow, at: anchor, isFresh: true)
    }

    /// Keep reset cards independent and reserve the second visual slot for points.
    /// Old snapshots may still contain a reset-cards metric; do not repeat it.
    public func displayMetrics(limit: Int = TokenBarWidgetConstants.maximumMetrics) -> [TokenBarWidgetMetric] {
        let visible = metrics.filter { $0.id != "reset-cards" }
        guard limit > 0 else { return [] }
        guard limit > 1, let credits = visible.first(where: { $0.id == "credits" }),
              let quota = visible.first(where: { $0.id != "credits" }) else { return Array(visible.prefix(limit)) }
        let remainder = visible.filter { $0.id != quota.id && $0.id != credits.id }
        return Array(([quota, credits] + remainder).prefix(limit))
    }

    public func resetCardsLabel(at now: Date) -> String? {
        guard observedAt != nil,
              let count = TokenBarResetCardCount.available(reportedCount: resetCards,
                    knownAvailableExpirations: resetCardExpirations ?? [], at: now) else { return nil }
        return "重置卡 " + freshnessLevel(at: now).formattedValue(String(count), observedAt: valueObservedAt ?? observedAt)
    }

    /// A host write cannot extend a provider observation's lifetime. The widget
    /// rechecks this at each timeline date, even if the host has stopped running.
    public func isFresh(at now: Date) -> Bool {
        freshnessLevel(at: now) == .fresh
    }

    public func freshnessLevel(at now: Date) -> FreshnessLevel {
        FreshnessLevel.classify(isConnected: status == .connected, observedAt: observedAt, at: now,
            additionalObservations: [valueObservedAt].compactMap { $0 }, resetsAt: metrics.compactMap(\.resetsAt),
            validUntil: freshUntil, requiresValidUntil: true)
    }

    public func displayValue(_ metric: TokenBarWidgetMetric, at now: Date) -> String {
        // An older host may have rounded 99.99% up to 100% in the cached label.
        // Preserve explicit unknown / unlimited states and the original sample time.
        let label = metric.value.hasSuffix("%") ? QuotaDisplay.percent(metric.remainingPercent) ?? metric.value : metric.value
        return freshnessLevel(at: now).formattedValue(label, observedAt: valueObservedAt ?? observedAt)
    }

    public func observationText(at now: Date, calendar: Calendar = .current) -> String {
        guard let observed = valueObservedAt ?? observedAt else { return displayStatus(at: now).title + " · 尚无读数" }
        return freshnessLevel(at: now).observationText(observedAt: observed, at: now, calendar: calendar)
            ?? "采集 " + FreshnessLevel.observationTime(observed, at: now, calendar: calendar)
    }

    public func displayStatus(at now: Date) -> TokenBarWidgetStatus {
        status == .connected && !isFresh(at: now) ? .stale : status
    }
}

public struct TokenBarWidgetMetric: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var value: String
    public var remainingPercent: Double?
    public var resetsAt: Date? = nil

    public init(id: String, label: String, value: String, remainingPercent: Double?, resetsAt: Date? = nil) {
        self.id = id
        self.label = label
        self.value = value
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
    }
}

public enum TokenBarWidgetSnapshotError: Error, Equatable {
    case unavailableContainer, invalidSnapshot, oversizedSnapshot, unavailableFile
}

/// Validation is shared by writer and reader. Shared data is a display schema,
/// never a second copy of credentials, provider responses or account configuration.
public extension TokenBarWidgetSnapshot {
    func validate() throws {
        guard schemaVersion == 1, Self.validDate(generatedAt), accounts.count <= TokenBarWidgetConstants.maximumAccounts,
              Set(accounts.map(\.id)).count == accounts.count,
              totalAccountCount.map({ $0 >= accounts.count && $0 <= 1000 }) ?? true else { throw TokenBarWidgetSnapshotError.invalidSnapshot }
        for account in accounts {
            guard Self.safeText(account.provider, maximum: 16),
                  account.plan.map({ Self.safeText($0, maximum: 80) }) ?? true,
                  account.email.map(Self.validEmail) ?? true,
                  account.observedAt.map(Self.validDate) ?? true,
                  account.valueObservedAt.map(Self.validDate) ?? true,
                  account.freshUntil.map(Self.validDate) ?? true,
                  account.rankingObservedAt.map(Self.validDate) ?? true,
                  account.metrics.count <= TokenBarWidgetConstants.maximumMetrics,
                  account.resetCards.map({ (0...TokenBarWidgetConstants.maximumResetCards).contains($0) }) ?? true,
                  Set(account.metrics.map(\.id)).count == account.metrics.count else { throw TokenBarWidgetSnapshotError.invalidSnapshot }
            if let until = account.freshUntil {
                guard let observed = account.observedAt, until <= observed.addingTimeInterval(FreshnessLevel.maximumAge) else { throw TokenBarWidgetSnapshotError.invalidSnapshot }
            }
            if let valueObserved = account.valueObservedAt {
                guard let observed = account.observedAt, valueObserved <= observed,
                      valueObserved <= generatedAt.addingTimeInterval(FreshnessLevel.futureTolerance),
                      account.freshUntil.map({ $0 <= valueObserved.addingTimeInterval(FreshnessLevel.maximumAge) }) ?? true else {
                    throw TokenBarWidgetSnapshotError.invalidSnapshot
                }
            }
            if let expirations = account.resetCardExpirations {
                guard let count = account.resetCards, expirations.count <= min(100, count),
                      expirations.allSatisfy({ Self.validDate($0) && $0 > generatedAt }) else {
                    throw TokenBarWidgetSnapshotError.invalidSnapshot
                }
            }
            let rankingAnchor = account.rankingObservedAtPresent == true ? account.rankingObservedAt : account.rankingObservedAt ?? account.observedAt
            if let ranking = rankingAnchor {
                guard let observed = account.observedAt, ranking <= observed,
                      ranking <= generatedAt.addingTimeInterval(ObservationClock.futureTolerance) else { throw TokenBarWidgetSnapshotError.invalidSnapshot }
                if let until = account.freshUntil, until > ranking.addingTimeInterval(FreshnessLevel.maximumAge) {
                    throw TokenBarWidgetSnapshotError.invalidSnapshot
                }
            }
            if account.rankingObservedAtPresent == true && account.rankingObservedAt == nil && account.status == .connected {
                throw TokenBarWidgetSnapshotError.invalidSnapshot
            }
            if account.status == .connected {
                guard account.observedAt != nil, account.freshUntil != nil else { throw TokenBarWidgetSnapshotError.invalidSnapshot }
            }
            if let window = account.urgencyWindow {
                guard window.hasValidCycle, Self.safeText(window.label, maximum: 80),
                      Self.validDate(window.startsAt), Self.validDate(window.resetsAt) else {
                    throw TokenBarWidgetSnapshotError.invalidSnapshot
                }
            }
            if account.observedAt == nil && (!account.metrics.isEmpty || account.resetCards != nil || account.urgencyWindow != nil) {
                throw TokenBarWidgetSnapshotError.invalidSnapshot
            }
            for metric in account.metrics {
                guard metric.id.range(of: "\\A[a-z0-9-]{1,64}\\z", options: .regularExpression) != nil,
                      Self.safeText(metric.label, maximum: 80), metric.value.count <= 64,
                      metric.resetsAt.map(Self.validDate) ?? true,
                      metric.value.range(of: "\\A(?:∞|不限量|—|<0\\.1%|<0\\.01 (?:tokens|requests|messages|credits|USD|点)|[0-9]+(?:\\.[0-9]+)?(?:%| (?:tokens|requests|messages|credits|USD|张|点))?)\\z", options: .regularExpression) != nil,
                      metric.remainingPercent.map({ $0.isFinite && (0...100).contains($0) }) ?? true else { throw TokenBarWidgetSnapshotError.invalidSnapshot }
            }
        }
    }

    private static func validDate(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && (1_577_836_800...4_102_444_800).contains(date.timeIntervalSince1970)
    }

    private static func safeText(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.count <= maximum &&
        value.range(of: "\\A[\\p{L}\\p{N} .·%()（）_+…-]+\\z", options: .regularExpression) != nil &&
        value.range(of: "bearer|secret|eyJ|sk-", options: [.caseInsensitive, .regularExpression]) == nil
    }

    private static func validEmail(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 254 &&
        value.range(of: "\\A[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\\.[A-Za-z]{2,63}\\z", options: .regularExpression) != nil
    }
}
