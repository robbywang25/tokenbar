import Foundation

struct DashboardAccountGroup: Identifiable {
    let id: String
    var accounts: [AccountConfig]

    var title: String {
        switch id {
        case "openai": return "OpenAI"
        case "anthropic": return "Anthropic"
        case "xai": return "xAI"
        case "cursor": return "Cursor"
        case "today": return "TodayAI"
        case "google": return "Google"
        case "antigravity": return "Antigravity"
        default: return "其他"
        }
    }
}

struct DashboardAccountList {
    private(set) var groups: [DashboardAccountGroup] = []
    private var total = 0
    private var favorites = 0
    private var attention = 0

    init(orderedAccounts: [AccountConfig], readings: [UUID: AccountReading],
         preferences: QuotaInsightPreferences, now: Date) {
        let threshold = preferences.thresholds.max() ?? 20
        for account in orderedAccounts where account.enabled {
            let reading = readings[account.id]
            if preferences.codingOnly && !account.isCoding(reading: reading) { continue }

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
            let provider = account.accountDisplayOrder.providerKey
            if groups.last?.id != provider {
                groups.append(DashboardAccountGroup(id: provider, accounts: []))
            }
            groups[groups.count - 1].accounts.append(account)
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
    var dashboardAccountList: DashboardAccountList {
        DashboardAccountList(orderedAccounts: orderedAccounts, readings: readings,
                             preferences: insightPreferences, now: now)
    }
}
