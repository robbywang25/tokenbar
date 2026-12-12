import Foundation
import TokenBarWidgetShared

struct DashboardAccountGroup: Identifiable {
    let id: String
    var accounts: [AccountConfig]
    var freshCount = 0

    var title: String { ProviderDisplayMetadata.groupTitle(id) }
}

struct DashboardAccountList {
    private(set) var groups: [DashboardAccountGroup] = []
    private(set) var hasEnabledAccounts = false
    private var total = 0
    private var favorites = 0
    private var attention = 0

    init(orderedAccounts: [AccountConfig], readings: [UUID: AccountReading],
         preferences: QuotaInsightPreferences, now: Date, query: String,
         identity: (AccountConfig) -> String) {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let threshold = preferences.thresholds.max() ?? 20
        for account in orderedAccounts where account.enabled {
            hasEnabledAccounts = true
            let reading = readings[account.id]
            if preferences.codingOnly && !account.isCoding(reading: reading) { continue }
            let provider = account.accountDisplayOrder.providerKey
            if !terms.isEmpty {
                // Search exactly the labels the card exposes, including a remembered
                // email only when it still belongs to this source and identity.
                let labels = [identity(account), account.serviceSummary(reading: reading),
                              ProviderDisplayMetadata.groupTitle(provider)]
                guard terms.allSatisfy({ term in labels.contains { $0.localizedCaseInsensitiveContains(term) } }) else { continue }
            }

            let isFavorite = preferences.favorites.contains(account.id)
            let needsAttention = QuotaInsightState.attentionReason(reading, now: now, threshold: threshold) != nil
            total += 1
            if isFavorite { favorites += 1 }
            if needsAttention { attention += 1 }

            switch preferences.filter {
            case .favorites where !isFavorite, .attention where !needsAttention: continue
            default: break
            }
            // orderedAccounts keeps each supplier contiguous, including when
            // its catalog overrides the default service and account weights.
            if groups.last?.id != provider {
                groups.append(DashboardAccountGroup(id: provider, accounts: []))
            }
            groups[groups.count - 1].accounts.append(account)
            if reading?.isFresh(at: now) == true { groups[groups.count - 1].freshCount += 1 }
        }
    }

    func count(for filter: QuotaAccountFilter) -> Int {
        switch filter {
        case .all: return total
        case .favorites: return favorites
        case .attention: return attention
        }
    }
}

extension AppStore {
    var dashboardAccountList: DashboardAccountList { dashboardAccountList(matching: "") }

    func dashboardAccountList(matching query: String) -> DashboardAccountList {
        DashboardAccountList(orderedAccounts: orderedAccounts, readings: readings,
                             preferences: insightPreferences, now: now, query: query,
                             identity: accountRegistry.accountIdentityLabel)
    }
}

extension AccountConfig {
    func serviceSummary(reading: AccountReading?) -> String {
        guard let plan = SubscriptionPlanLabel.displayName(planName: reading?.planName,
                                                          multiplier: reading?.planMultiplier,
                                                          isCodex: isCodexService) else {
            return displayService
        }
        return displayService + " · " + plan
    }
}
