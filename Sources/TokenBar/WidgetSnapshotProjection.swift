import Foundation
import TokenBarWidgetShared

extension AppStore {
    /// An explicit display projection. Never pass account configuration or raw
    /// provider responses to the widget's shared container.
    func widgetSnapshot(at date: Date = Date()) -> TokenBarWidgetSnapshot? {
        guard !isDemo else { return nil }
        // Resolve the initial default once. Rebuilding the full metric catalog
        // for each window makes a 30-account projection unnecessarily quadratic.
        let currentReadings = readings
        let selection = menuBarPresenter.effectiveMenuSelection
        let selected = Set(menuBarPresenter.availableMenuMetrics.filter { selection.contains($0.id) }.map(\.accountID))
        let eligible = orderedAccounts.filter { account in
            guard account.enabled else { return false }
            let reading = currentReadings[account.id]
            let priority = reading?.widgetPriority ?? .normal
            return priority.isEligibleForWidget(unsubscribed: reading?.unsubscribed)
        }
        let prioritized = eligible.enumerated().sorted { first, second in
            let leftPriority = (currentReadings[first.element.id]?.widgetPriority ?? .normal).priorityRank
            let rightPriority = (currentReadings[second.element.id]?.widgetPriority ?? .normal).priorityRank
            if leftPriority != rightPriority { return leftPriority < rightPriority }
            let leftSelected = selected.contains(first.element.id), rightSelected = selected.contains(second.element.id)
            if leftSelected != rightSelected { return leftSelected && !rightSelected }
            return first.offset < second.offset
        }.map(\.element)
        let rows = prioritized.map { account in
            widgetAccount(account, reading: currentReadings[account.id], at: date, selection: selection)
        }
        var snapshot = TokenBarWidgetSnapshot(generatedAt: date, accounts: rows, totalAccountCount: eligible.count)
        let ranked = snapshot.rankedAccounts(at: date)
        snapshot.accounts = Array([TokenWidgetPriority.pinned, .normal, .low].flatMap { priority in
            ranked.filter { ($0.widgetPriority ?? .normal) == priority }
        }.prefix(TokenBarWidgetConstants.maximumDisplayedAccounts))
        snapshot.accounts = snapshot.displayOrderedAccounts()
        return snapshot
    }

    private func widgetAccount(_ account: AccountConfig, reading: AccountReading?, at date: Date, selection: Set<String>) -> TokenBarWidgetAccount {
        let observed = reading?.lastSuccessAt.flatMap { value in
            Self.widgetDate(value) && value <= date.addingTimeInterval(FreshnessLevel.futureTolerance) ? value : nil
        }
        let rankingObserved: Date? = {
            guard let reading, let observed else { return nil }
            if reading.sourceCollectedAtPresent == true || reading.sourceCollectedAt != nil {
                guard let source = reading.sourceCollectedAt, Self.widgetDate(source), source <= date.addingTimeInterval(FreshnessLevel.futureTolerance) else { return nil }
                return min(observed, source)
            }
            return observed
        }()
        let provider = Self.widgetText(account.menuAgentPrefix, maximum: 16) ?? "JSON"
        let rawPlan = SubscriptionPlanLabel.displayName(planName: reading?.planName, multiplier: reading?.planMultiplier,
                                                      isCodex: account.isCodexService)
        let plan = rawPlan.flatMap { Self.widgetText($0, maximum: 80) }
        let status = reading.map { TokenBarWidgetStatus(rawValue: $0.displayStatus(at: date).rawValue) ?? .unavailable } ?? .notConfigured
        var freshUntil: Date?
        if let reading, observed != nil, reading.freshnessLevel(at: date) == .fresh {
            freshUntil = reading.freshnessDeadline.flatMap { Self.widgetDate($0) ? $0 : nil }
        }

        var projected: [(metric: TokenBarWidgetMetric, selected: Bool)] = []
        var resetCards: Int?
        var resetCardExpirations: [Date]?
        var urgencyWindow: QuotaUrgencyWindow?
        if let reading, observed != nil {
            let allowedWindowIDs = ProviderCatalog.shared.urgencyWindowIDs(providerKey: account.accountDisplayOrder.providerKey)
            let windows = reading.windows.filter {
                $0.group == "default" && !$0.unlimited && (allowedWindowIDs == nil || allowedWindowIDs!.contains($0.id.lowercased()))
            }.compactMap { window -> QuotaUrgencyWindow? in
                guard let percent = window.remainingPercent, let start = window.startsAt, let reset = window.resetsAt,
                      Self.widgetDate(start), Self.widgetDate(reset) else { return nil }
                let label = Self.widgetText(window.title + (window.model.map { " · " + $0 } ?? ""), maximum: 80) ?? "额度"
                return QuotaUrgencyWindow(label: label, remainingPercent: percent, startsAt: start, resetsAt: reset)
            }
            if let planningDate = reading.isFresh(at: date) ? date : rankingObserved {
                urgencyWindow = QuotaUrgency.primaryWindow(from: windows, at: planningDate, isFresh: true)
            }
            for (index, window) in reading.visibleWindows.enumerated() {
                let value: String
                let percent: Double?
                if window.unlimited { value = "∞"; percent = nil }
                else if let remaining = window.remainingPercent, remaining.isFinite, (0...100).contains(remaining) {
                    value = Self.widgetNumber(remaining, digits: 1) + "%"
                    percent = remaining
                } else if let remaining = window.remaining, Self.widgetAmount(remaining),
                          ["tokens", "requests", "messages", "credits", "USD"].contains(window.unit) {
                    value = Self.widgetNumber(remaining, digits: 2) + " " + window.unit
                    percent = nil
                } else { continue }
                let title = window.title + (window.model.map { " · " + $0 } ?? "")
                let label = Self.widgetText(title, maximum: 80) ?? "额度"
                let reset = window.resetsAt.flatMap { Self.widgetDate($0) ? $0 : nil }
                projected.append((TokenBarWidgetMetric(id: "window-\(index)", label: label, value: value, remainingPercent: percent, resetsAt: reset),
                                  selection.contains(MenuQuotaMetric.selectionID(accountID: account.id, windowID: window.id))))
            }
            if reading.unlimitedCredits || reading.credits.map(Self.widgetAmount) == true {
                let selected = selection.contains(account.id.uuidString + "#credits")
                let value = reading.unlimitedCredits ? "∞" : Self.widgetNumber(reading.credits!, digits: 2) + " 点"
                projected.append((TokenBarWidgetMetric(id: "credits", label: "剩余点数", value: value, remainingPercent: nil), selected))
            }
            let cardAvailability = ResetCardAvailability(reading: reading, at: date)
            if let count = cardAvailability.availableCount {
                resetCards = count
                resetCardExpirations = cardAvailability.pendingExpirations.isEmpty ? nil : Array(cardAvailability.pendingExpirations.prefix(100))
            }
        }
        let ordered = projected.filter(\.selected) + projected.filter { !$0.selected }
        let valueObserved = observed == nil ? nil : reading?.observationTime.flatMap {
            Self.widgetDate($0) && $0 <= date.addingTimeInterval(FreshnessLevel.futureTolerance) ? $0 : nil
        }
        var metrics = Array(ordered.prefix(TokenBarWidgetConstants.maximumMetrics).map(\.metric))
        // Keep the selected quota order, but never lose known points behind three windows.
        if let credits = projected.first(where: { $0.metric.id == "credits" })?.metric,
           !metrics.contains(where: { $0.id == "credits" }) {
            metrics = Array(metrics.prefix(TokenBarWidgetConstants.maximumMetrics - 1)) + [credits]
        }
        return TokenBarWidgetAccount(id: account.id, email: AccountEmail.validated(accountRegistry.accountEmail(account)), provider: provider, plan: plan,
                                     status: status, observedAt: observed, freshUntil: freshUntil,
                                     metrics: metrics, resetCards: resetCards, urgencyWindow: urgencyWindow,
                                     rankingObservedAt: rankingObserved, rankingObservedAtPresent: true,
                                     resetCardExpirations: resetCardExpirations, displayOrder: account.accountDisplayOrder,
                                     widgetPriority: reading?.widgetPriority, unsubscribed: reading?.unsubscribed,
                                     valueObservedAt: valueObserved)
    }

    private static func widgetDate(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && (1_577_836_800...4_102_444_800).contains(date.timeIntervalSince1970)
    }

    private static func widgetAmount(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= 9_007_199_254_740_991
    }

    private static func widgetText(_ value: String, maximum: Int) -> String? {
        guard !value.isEmpty,
              value.range(of: "\\A[\\p{L}\\p{N} .·%()（）_+…-]+\\z", options: .regularExpression) != nil,
              value.range(of: "bearer|secret|eyJ|sk-", options: [.caseInsensitive, .regularExpression]) == nil else { return nil }
        return String(value.prefix(maximum))
    }

    private static func widgetNumber(_ number: Double, digits: Int) -> String {
        let minimum = pow(10, -Double(digits))
        if number > 0, number < minimum {
            return "<" + String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, minimum)
        }
        var text = String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, number == 0 ? 0 : number)
        while text.contains("."), text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}
