import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class MenuBarPresenter {
    struct StatusItemSnapshot {
        let title: MenuBarTitle
        let accessibilityTitle: String
        let toolTip: String
    }

    unowned let store: AppStore
    init(store: AppStore) { self.store = store }

    func statusItemSnapshot() -> StatusItemSnapshot {
        let metrics = selectedMenuMetrics
        let accountsByID = Dictionary(store.accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var readingsByID: [UUID: (reading: AccountReading, historical: Bool)?] = [:]
        func resolvedReading(_ id: UUID) -> (reading: AccountReading, historical: Bool)? {
            if let existing = readingsByID[id] { return existing }
            let value = menuReading(for: id, account: accountsByID[id])
            readingsByID[id] = value
            return value
        }

        let items = metrics.map { metric -> MenuBarTitle.Item in
            let account = accountsByID[metric.accountID]
            let display = resolvedReading(metric.accountID)
            let value = menuValue(metric, display: display)
            return MenuBarTitle.Item(
                accountID: metric.accountID,
                prefix: account?.menuAgentPrefix ?? "JSON",
                logo: account.flatMap { ProviderCatalog.shared.logo(kind: $0.provider.rawValue, serviceLabel: $0.serviceLabel) },
                value: value,
                freshness: display.map { $0.reading.freshnessLevel(at: store.now, historical: $0.historical) } ?? .stale
            )
        }
        let barTitle = MenuBarTitle(items: items, showsAgentIcon: store.showsAgentPrefix)

        let axTitle: String = {
            guard !metrics.isEmpty else { return "—" }
            if !store.showsAgentPrefix {
                return items.map(\.value).joined(separator: " · ")
            }
            var previousAccount: UUID?
            var previousPrefix: String?
            return zip(metrics, items).map { metric, item in
                let showPrefix = previousAccount != metric.accountID || previousPrefix != item.prefix
                previousAccount = metric.accountID
                previousPrefix = item.prefix
                return showPrefix ? item.prefix + " " + item.value : item.value
            }.joined(separator: " · ")
        }()

        let tooltip: String = {
            guard !metrics.isEmpty else { return "未选择菜单栏额度" }
            return zip(metrics, items).map { metric, item in
                let display = resolvedReading(metric.accountID)
                let value = item.value
                let detail: String
                if value == "—" { detail = "当前未知" }
                else if metric.kind == .credits, let display {
                    let reading = display.reading
                    let level = reading.freshnessLevel(at: store.now, historical: display.historical)
                    if reading.unlimitedCredits { detail = level.formattedValue("不限量", observedAt: reading.observationTime) }
                    else if let credits = reading.credits { detail = level.formattedValue(AppStore.exactCredits(credits) + " 点", observedAt: reading.observationTime) }
                    else { detail = "当前未知" }
                } else { detail = value }
                let history: String
                if let display, display.historical,
                   let observation = FreshnessLevel.stale.observationText(observedAt: display.reading.observationTime, at: store.now) {
                    history = "（" + observation + "；当前" +
                        (store.readingCache[metric.accountID]?.reading?.displayStatus(at: store.now).title ?? "未更新") + "）"
                } else { history = "" }
                let service = accountsByID[metric.accountID]?.displayService ?? "JSON"
                return "\(metric.accountName) · \(service) · \(metric.windowLabel)：\(detail)\(history)"
            }.joined(separator: "\n")
        }()

        return StatusItemSnapshot(title: barTitle, accessibilityTitle: axTitle, toolTip: tooltip)
    }

    var menuBarTitle: MenuBarTitle { statusItemSnapshot().title }
    var menuTitle: String { statusItemSnapshot().accessibilityTitle }

    func setShowsAgentPrefix(_ enabled: Bool) {
        guard store.showsAgentPrefix != enabled else { return }
        store.showsAgentPrefix = enabled
        if !store.isDemo { store.defaults.set(enabled, forKey: AppStore.agentPrefixKey) }
        if !store.isDemo { store.onSavedStateChange?() }
    }

    var menuTooltip: String { statusItemSnapshot().toolTip }

    var availableMenuMetrics: [MenuQuotaMetric] {
        let activeIDs = Set(store.accounts.lazy.filter(\.enabled).map(\.id))
        return store.menuMetricCatalog.filter { $0.isVisibleInUI && activeIDs.contains($0.accountID) }
    }

    var menuMetricCatalog: [MenuQuotaMetric] {
        let rememberedByAccount = Dictionary(grouping: store.rememberedMenuMetrics, by: \.accountID)
        return store.orderedAccounts.flatMap { account -> [MenuQuotaMetric] in
            let identityLabel = store.accountIdentityLabel(account)
            let reading = store.readingCache[account.id]?.reading
            let windows = reading?.windows ?? []
            var current = windows.filter { $0.remainingPercent != nil }.map { window in
                MenuQuotaMetric(accountID: account.id, windowID: window.id, accountName: identityLabel,
                                windowLabel: window.title + (window.model.map { " · " + $0 } ?? ""), group: window.group)
            }
            if let reading, reading.credits != nil || reading.unlimitedCredits {
                current.append(MenuQuotaMetric(accountID: account.id, windowID: "", accountName: identityLabel,
                                               windowLabel: "剩余点数", group: "credits", kind: .credits))
            }
            let currentIDs = Set(current.map(\.id))
            let previous = (rememberedByAccount[account.id] ?? []).filter { !currentIDs.contains($0.id) }.map { metric in
                var metric = metric
                metric.accountName = identityLabel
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
        let blocked = store.blockedQuotaSourceIDs
        let unblockedEnabledIDs = Set(store.accounts.filter {
            $0.enabled && $0.snapshotSourceID.map(blocked.contains) != true
        }.map(\.id))
        guard let metric = store.availableMenuMetrics.first(where: { metric in
            metric.kind != .credits && metric.group == "default" && unblockedEnabledIDs.contains(metric.accountID)
        }) else { return [] }
        return [metric.id]
    }
    var selectedMenuMetricIDs: Set<String> { store.effectiveMenuSelection }
    var selectedMenuMetrics: [MenuQuotaMetric] {
        let selected = store.effectiveMenuSelection
        let enabledIDs = Set(store.accounts.lazy.filter(\.enabled).map(\.id))
        return store.availableMenuMetrics.filter { selected.contains($0.id) && enabledIDs.contains($0.accountID) }
    }
    func menuReading(for id: UUID) -> (reading: AccountReading, historical: Bool)? {
        menuReading(for: id, account: store.accounts.first { $0.id == id })
    }
    private func menuReading(for id: UUID, account: AccountConfig?) -> (reading: AccountReading, historical: Bool)? {
        guard let account, account.enabled else { return nil }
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
        menuValue(metric, display: menuReading(for: metric.accountID))
    }
    private func menuValue(_ metric: MenuQuotaMetric, display: (reading: AccountReading, historical: Bool)?) -> String {
        guard let display else { return "—" }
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
