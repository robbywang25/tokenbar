import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class MenuBarPresenter {
    unowned let store: AppStore
    init(store: AppStore) { self.store = store }

    var menuBarTitle: MenuBarTitle {
        MenuBarTitle(items: store.selectedMenuMetrics.map { metric in
            let account = store.accounts.first { $0.id == metric.accountID }
            let display = menuReading(for: metric.accountID)
            return MenuBarTitle.Item(accountID: metric.accountID, prefix: account?.menuAgentPrefix ?? "JSON",
                logo: account.flatMap { ProviderCatalog.shared.logo(kind: $0.provider.rawValue, serviceLabel: $0.serviceLabel) }, value: menuValue(metric),
                freshness: display.map { $0.reading.freshnessLevel(at: store.now, historical: $0.historical) } ?? .stale)
        }, showsAgentIcon: store.showsAgentPrefix)
    }
    var menuTitle: String {
        let metrics = store.selectedMenuMetrics
        guard !metrics.isEmpty else { return "—" }
        guard store.showsAgentPrefix else { return metrics.map(menuValue).joined(separator: " · ") }
        var previousAccount: UUID?
        var previousPrefix: String?
        return metrics.map { metric in
            let prefix = store.accounts.first(where: { $0.id == metric.accountID })?.menuAgentPrefix ?? "JSON"
            let value = menuValue(metric)
            let showPrefix = previousAccount != metric.accountID || previousPrefix != prefix
            previousAccount = metric.accountID
            previousPrefix = prefix
            return showPrefix ? prefix + " " + value : value
        }.joined(separator: " · ")
    }
    func setShowsAgentPrefix(_ enabled: Bool) {
        guard store.showsAgentPrefix != enabled else { return }
        store.showsAgentPrefix = enabled
        if !store.isDemo { store.defaults.set(enabled, forKey: AppStore.agentPrefixKey) }
        if !store.isDemo { store.onSavedStateChange?() }
    }
    var menuTooltip: String {
        let metrics = store.selectedMenuMetrics
        guard !metrics.isEmpty else { return "未选择菜单栏额度" }
        return metrics.map { metric in
            let value = menuValue(metric)
            let detail: String
            if value == "—" { detail = "当前未知" }
            else if metric.kind == .credits, let reading = menuReading(for: metric.accountID)?.reading {
                let level = reading.freshnessLevel(at: store.now, historical: menuReading(for: metric.accountID)?.historical == true)
                if reading.unlimitedCredits { detail = level.formattedValue("不限量", observedAt: reading.observationTime) }
                else if let credits = reading.credits { detail = level.formattedValue(AppStore.exactCredits(credits) + " 点", observedAt: reading.observationTime) }
                else { detail = "当前未知" }
            } else { detail = value }
            let history: String
            if let display = menuReading(for: metric.accountID), display.historical,
               let observation = FreshnessLevel.stale.observationText(observedAt: display.reading.observationTime, at: store.now) {
                history = "（" + observation + "；当前" +
                    (store.readingCache[metric.accountID]?.reading?.displayStatus(at: store.now).title ?? "未更新") + "）"
            } else { history = "" }
            let service = store.accounts.first { $0.id == metric.accountID }?.displayService ?? "JSON"
            return "\(metric.accountName) · \(service) · \(metric.windowLabel)：\(detail)\(history)"
        }.joined(separator: "\n")
    }
    var availableMenuMetrics: [MenuQuotaMetric] {
        let activeIDs = Set(store.accounts.filter(\.enabled).map(\.id))
        return store.menuMetricCatalog.filter { $0.isVisibleInUI && activeIDs.contains($0.accountID) }
    }
    var menuMetricCatalog: [MenuQuotaMetric] {
        store.orderedAccounts.flatMap { account -> [MenuQuotaMetric] in
            let windows = store.readingCache[account.id]?.reading?.windows ?? []
            var current = windows.filter { $0.remainingPercent != nil }.map { window in
                MenuQuotaMetric(accountID: account.id, windowID: window.id, accountName: store.accountIdentityLabel(account),
                                windowLabel: window.title + (window.model.map { " · " + $0 } ?? ""), group: window.group)
            }
            if let reading = store.readingCache[account.id]?.reading, reading.credits != nil || reading.unlimitedCredits {
                current.append(MenuQuotaMetric(accountID: account.id, windowID: "", accountName: store.accountIdentityLabel(account),
                                               windowLabel: "剩余点数", group: "credits", kind: .credits))
            }
            let currentIDs = Set(current.map(\.id))
            let previous = store.rememberedMenuMetrics.filter { $0.accountID == account.id && !currentIDs.contains($0.id) }.map { metric in
                var metric = metric
                metric.accountName = store.accountIdentityLabel(account)
                // An existing window may change group or stop providing a
                // percentage. Its old default label must not revive Reserve.
                if metric.kind != .credits, let window = windows.first(where: { $0.id == metric.windowID }) {
                    metric.group = window.group
                    metric.windowLabel = window.title + (window.model.map { " · " + $0 } ?? "")
                }
                return metric
            }
            return current + previous
        }
    }
    func menuQuotaSelected(accountID: UUID, windowID: String) -> Bool {
        store.effectiveMenuSelection.contains(MenuQuotaMetric.selectionID(accountID: accountID, windowID: windowID))
    }
    func setMenuQuota(accountID: UUID, windowID: String, enabled: Bool) {
        guard let metric = store.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == accountID && $0.windowID == windowID }) else { return }
        setMenuMetric(metric, enabled: enabled)
    }
    func menuMetricSelected(_ metric: MenuQuotaMetric) -> Bool {
        store.effectiveMenuSelection.contains(metric.id)
    }
    func setMenuMetric(_ metric: MenuQuotaMetric, enabled: Bool) {
        let id = metric.id
        guard store.availableMenuMetrics.contains(where: { $0.id == id }) else { return }
        var selection = store.effectiveMenuSelection
        if enabled { selection.insert(id) } else { selection.remove(id) }
        store.menuQuotaSelection = selection
        rememberMenuChoices()
        store.publishWidgetSnapshot()
    }
    var effectiveMenuSelection: Set<String> {
        if let menuQuotaSelection = store.menuQuotaSelection { return MenuPresetsSync.resolvedSelection(Array(menuQuotaSelection), store: store) }
        guard let metric = store.availableMenuMetrics.first(where: { metric in
            metric.kind != .credits && metric.group == "default" && store.accounts.contains(where: {
                $0.id == metric.accountID && $0.enabled && $0.snapshotSourceID.map(store.blockedQuotaSourceIDs.contains) != true
            })
        }) else { return [] }
        return [metric.id]
    }
    var selectedMenuMetricIDs: Set<String> { store.effectiveMenuSelection }
    var selectedMenuMetrics: [MenuQuotaMetric] {
        let selected = store.effectiveMenuSelection
        return store.availableMenuMetrics.filter { metric in selected.contains(metric.id) && store.accounts.contains(where: { $0.id == metric.accountID && $0.enabled }) }
    }
    func menuReading(for id: UUID) -> (reading: AccountReading, historical: Bool)? {
        guard let account = store.accounts.first(where: { $0.id == id && $0.enabled }) else { return nil }
        guard account.snapshotSourceID.map(store.blockedQuotaSourceIDs.contains) != true,
              store.readingCache[id]?.sourceSignature == AccountEmail.sourceSignature(account) else { return nil }
        let current = store.readingCache[id]?.reading
        if let current, MenuReadingCache.blocksFallback(current) { return nil }
        if let current, current.freshnessLevel(at: store.now) == .fresh { return (current, false) }
        let cached = store.readingCache[id]?.menu.flatMap {
            $0.matches(account, current: current) && MenuReadingCache.accepts($0.reading, at: store.now) ? $0.reading : nil
        }
        if let current, MenuReadingCache.accepts(current, at: store.now),
           cached == nil || current.lastSuccessAt! >= cached!.lastSuccessAt! { return (current, true) }
        if let cached, MenuReadingCache.accepts(cached, at: store.now) { return (cached, true) }
        return nil
    }
    func rememberMenuReadings() {
        guard !store.isDemo else { return }
        for account in store.accounts {
            let id = account.id
            if let cached = store.readingCache[id]?.menu, !cached.matches(account, current: store.readingCache[id]?.reading) {
                store.readingCache[id]?.menu = nil
            }
            guard let reading = store.readingCache[id]?.reading, MenuReadingCache.accepts(reading, at: store.now) else { continue }
            if let old = store.readingCache[id]?.menu?.reading.lastSuccessAt, let observed = reading.lastSuccessAt, observed < old { continue }
            store.readingCache[id]?.menu = MenuReadingCache(account: account, reading: reading)
        }
    }
    func menuValue(_ metric: MenuQuotaMetric) -> String {
        guard let display = menuReading(for: metric.accountID) else { return "—" }
        let reading = display.reading
        let level = reading.freshnessLevel(at: store.now, historical: display.historical)
        if metric.kind == .credits {
            if reading.unlimitedCredits { return level.formattedValue("∞", observedAt: reading.observationTime) }
            guard let credits = reading.credits, credits.isFinite, credits >= 0 else { return "—" }
            return level.formattedValue(AppStore.compactCredits(credits), observedAt: reading.observationTime)
        }
        guard let percent = reading.visibleWindows.first(where: { $0.id == metric.windowID })?.remainingPercent,
              percent.isFinite, (0...100).contains(percent) else { return "—" }
        return level.formattedValue("\(Int(percent.rounded()))%", observedAt: reading.observationTime)
    }
    func loadMenuPreferences() {
        store.showsAgentPrefix = store.defaults.object(forKey: AppStore.agentPrefixKey) == nil ? true : store.defaults.bool(forKey: AppStore.agentPrefixKey)
        store.menuQuotaSelection = store.defaults.stringArray(forKey: AppStore.menuSelectionKey).map(Set.init)
        if let data = store.defaults.data(forKey: AppStore.menuMetricsKey), data.count <= 1_048_576,
           let metrics = try? JSONDecoder().decode([MenuQuotaMetric].self, from: data), metrics.count <= 1_950 {
            store.rememberedMenuMetrics = metrics
        } else { store.rememberedMenuMetrics = [] }
    }
    func rememberMenuChoices(persist: Bool = true) {
        let removedAccounts = Set(store.rememberedMenuMetrics.map(\.accountID)).subtracting(store.accounts.map(\.id))
        let savedIDs = Set(store.menuPresets.flatMap { MenuPresetsSync.resolvedSelection($0.selection, store: store) })
        if persist, let selected = store.menuQuotaSelection, !removedAccounts.isEmpty {
            // Explicit account removal still clears standalone choices, but never a saved preset.
            store.menuQuotaSelection = selected.filter { id in
                savedIDs.contains(id) || !removedAccounts.contains { id.hasPrefix($0.uuidString + "/") || id == $0.uuidString + "#credits" }
            }
        }
        store.rememberedMenuMetrics = store.menuMetricCatalog
        if persist { store.menuPresetsController.seedIfNeeded() }
        guard persist, !store.isDemo else { return }
        if let selected = store.menuQuotaSelection { store.defaults.set(selected.sorted(), forKey: AppStore.menuSelectionKey) }
        else { store.defaults.removeObject(forKey: AppStore.menuSelectionKey) }
        if let data = try? JSONEncoder().encode(store.rememberedMenuMetrics) { store.defaults.set(data, forKey: AppStore.menuMetricsKey) }
    }

}
