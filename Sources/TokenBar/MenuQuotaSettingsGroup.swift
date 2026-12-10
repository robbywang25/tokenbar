import Foundation

struct MenuQuotaSettingsGroup: Identifiable {
    let account: AccountConfig
    let metrics: [MenuQuotaMetric]
    var id: UUID { account.id }

    static func groups<Metrics: Sequence>(accounts: [AccountConfig], metrics: Metrics) -> [Self]
        where Metrics.Element == MenuQuotaMetric {
        let metricsByAccount = Dictionary(grouping: metrics, by: \.accountID)
        return accounts.filter(\.enabled).compactMap { account in
            let accountMetrics = metricsByAccount[account.id] ?? []
            return accountMetrics.isEmpty ? nil : Self(account: account, metrics: accountMetrics)
        }
    }
}
