import Foundation

/// A value snapshot for one body evaluation. Never retained across store updates.
struct QuotaAnalysisProjection {
    let accounts: [AccountConfig]
    let accountLabels: [UUID: String]
    let rows: [QuotaAnalysisRow]
    let windowChoices: [QuotaAnalysisRow]
    let selected: QuotaAnalysisRow?
    let comparisonCandidates: [QuotaAnalysisRow]
    let comparison: QuotaAnalysisRow?
    let events: [ResetCalendarEvent]

    @MainActor
    init(store: AppStore, selection: QuotaAnalysisSelection,
         didBuild: ((QuotaAnalysisProjectionStep) -> Void)? = nil) {
        let accounts = store.orderedAccounts.filter(\.enabled)
        var labels: [UUID: String] = [:]
        var rows: [QuotaAnalysisRow] = []
        for account in accounts {
            let label = store.accountRegistry.accountIdentityLabel(account)
            labels[account.id] = label
            guard let reading = store.presentationReading(for: account) else { continue }
            let product = store.quotaProduct(for: account, reading: reading)
            let email = store.accountRegistry.accountEmail(account)
            rows += reading.visibleWindows.compactMap { window in
                QuotaAnalysisRow(account: account, reading: reading, window: window,
                    accountLabel: label, product: product, verifiedEmail: email)
            }
        }
        didBuild?(.rows)
        let selected = selection.selected(in: rows)
        let candidates = selected.map { selected in rows.filter { selected.isComparable(to: $0) } } ?? []
        self.accounts = accounts
        self.accountLabels = labels
        self.rows = rows
        windowChoices = rows.filter { $0.account.id.uuidString == selection.accountID }
        self.selected = selected
        comparisonCandidates = candidates
        comparison = candidates.first { $0.account.id.uuidString == selection.comparisonID }
        // Use the same epoch guards and source/archive deduplication as calendarModel.
        events = ResetCalendarModel(accounts: accounts, readings: store.readings,
            history: store.isDemo ? ResetCalendarHistory() : store.resetCalendarHistory,
            now: store.now, identity: { labels[$0.id] ?? $0.name }).events
        didBuild?(.calendar)
    }
}

// Internal observation point for render-scoped projection regression tests.
enum QuotaAnalysisProjectionStep: Hashable { case rows, calendar }
