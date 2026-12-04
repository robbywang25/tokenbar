import Foundation
import TokenBarWidgetShared

extension AppStore {
    var enabledAccounts: [AccountConfig] { accountRegistry.enabledAccounts }
    var disabledAccounts: [AccountConfig] { accountRegistry.disabledAccounts }
    func setAccountEnabled(_ account: AccountConfig, enabled: Bool) { accountRegistry.setAccountEnabled(account, enabled: enabled) }
    func accountEmail(_ account: AccountConfig) -> String? { accountRegistry.accountEmail(account) }
    func setQuotaSourceAuthorization(_ sourceID: UUID, allowed: Bool) { accountRegistry.setQuotaSourceAuthorization(sourceID, allowed: allowed) }
    func quarantineBlockedQuotaReadings() { accountRegistry.quarantineBlockedQuotaReadings() }
    func accountIdentityLabel(_ account: AccountConfig) -> String { accountRegistry.accountIdentityLabel(account) }
    func accountIdentityHelp(_ account: AccountConfig) -> String { accountRegistry.accountIdentityHelp(account) }
    func rememberAccountEmails() { accountRegistry.rememberAccountEmails() }
    func connectSnapshotSource(_ config: AccountConfig, secret: String? = nil) async throws { try await accountRegistry.connectSnapshotSource(config, secret: secret) }
    func setAccountDiscovery(_ id: UUID, enabled: Bool) { accountRegistry.setAccountDiscovery(id, enabled: enabled) }
    func restoreExcludedAccounts(_ id: UUID) { accountRegistry.restoreExcludedAccounts(id) }
    func disconnectSnapshotSource(_ id: UUID) { accountRegistry.disconnectSnapshotSource(id) }
    @discardableResult
    func reconcileSnapshotAccounts(_ catalogs: [UUID: SnapshotCatalog]) -> Bool { accountRegistry.reconcileSnapshotAccounts(catalogs) }
    func connect(_ config: AccountConfig, secret: String? = nil) async throws { try await accountRegistry.connect(config, secret: secret) }
    @discardableResult
    func remove(_ config: AccountConfig) -> Error? { accountRegistry.remove(config) }
    func connectLocalAccounts() async { await accountRegistry.connectLocalAccounts() }
    var activeMenuPreset: MenuPreset? { menuPresetsController.active }
    var isMenuPresetModified: Bool { menuPresetsController.isModified }
    func createMenuPreset(name: String) { menuPresetsController.create(name: name) }
    func renameMenuPreset(id: UUID, name: String) { menuPresetsController.rename(id: id, name: name) }
    func deleteMenuPreset(id: UUID) { menuPresetsController.delete(id: id) }
    func selectMenuPreset(id: UUID) { menuPresetsController.select(id: id) }
    func saveActiveMenuPreset() { menuPresetsController.saveActive() }
    var menuBarTitle: MenuBarTitle { menuBarPresenter.menuBarTitle }
    var menuTitle: String { menuBarPresenter.menuTitle }
    func setShowsAgentPrefix(_ enabled: Bool) { menuBarPresenter.setShowsAgentPrefix(enabled) }
    var menuTooltip: String { menuBarPresenter.menuTooltip }
    var availableMenuMetrics: [MenuQuotaMetric] { menuBarPresenter.availableMenuMetrics }
    var menuMetricCatalog: [MenuQuotaMetric] { menuBarPresenter.menuMetricCatalog }
    func menuQuotaSelected(accountID: UUID, windowID: String) -> Bool { menuBarPresenter.menuQuotaSelected(accountID: accountID, windowID: windowID) }
    func setMenuQuota(accountID: UUID, windowID: String, enabled: Bool) { menuBarPresenter.setMenuQuota(accountID: accountID, windowID: windowID, enabled: enabled) }
    func menuMetricSelected(_ metric: MenuQuotaMetric) -> Bool { menuBarPresenter.menuMetricSelected(metric) }
    func setMenuMetric(_ metric: MenuQuotaMetric, enabled: Bool) { menuBarPresenter.setMenuMetric(metric, enabled: enabled) }
    var effectiveMenuSelection: Set<String> { menuBarPresenter.effectiveMenuSelection }
    var selectedMenuMetricIDs: Set<String> { menuBarPresenter.selectedMenuMetricIDs }
    var selectedMenuMetrics: [MenuQuotaMetric] { menuBarPresenter.selectedMenuMetrics }
    func menuReading(for id: UUID) -> (reading: AccountReading, historical: Bool)? { menuBarPresenter.menuReading(for: id) }
    func rememberMenuReadings() { menuBarPresenter.rememberMenuReadings() }
    func menuValue(_ metric: MenuQuotaMetric) -> String { menuBarPresenter.menuValue(metric) }
    func loadMenuPreferences() { menuBarPresenter.loadMenuPreferences() }
    func rememberMenuChoices(persist: Bool = true) { menuBarPresenter.rememberMenuChoices(persist: persist) }
    func refresh(historyOnly: Bool = false, bypassBackoff: Bool = true) async { await refreshScheduler.refresh(historyOnly: historyOnly, bypassBackoff: bypassBackoff) }
    func refreshSourceKey(_ account: AccountConfig) -> String { refreshScheduler.refreshSourceKey(account) }
    func performRefresh(historyOnly: Bool, bypassBackoff: Bool) async { await refreshScheduler.performRefresh(historyOnly: historyOnly, bypassBackoff: bypassBackoff) }
    func schedulePoll() { refreshScheduler.schedulePoll() }
    func load() { storePersistence.load() }
    func loadReadingCache() { storePersistence.loadReadingCache() }
    func loadLegacyCache<Value: Codable>(_ name: String, key: AppIssue.Key) -> [UUID: Value] { storePersistence.loadLegacyCache(name, key: key) }
    func loadResetCalendarHistory() { storePersistence.loadResetCalendarHistory() }
    func recordResetHistory(account: AccountConfig, previous: AccountReading?, next: AccountReading) { storePersistence.recordResetHistory(account: account, previous: previous, next: next) }
    @discardableResult
    func persistResetCalendarHistoryIfNeeded() -> Bool { storePersistence.persistResetCalendarHistoryIfNeeded() }
    func save<T: Encodable>(_ value: T, name: String) throws { try storePersistence.save(value, name: name) }
    func requireWritableAccounts() throws { try storePersistence.requireWritableAccounts() }
    @discardableResult
    func persistReadings() -> Bool { storePersistence.persistReadings() }
    func cloudKey(_ account: AccountConfig) -> String { storeCloudSync.cloudKey(account) }
    func exportCloudRecords() throws -> [String: SyncJSON] { try storeCloudSync.exportCloudRecords() }
    func preservingAccountSwitches(in records: [String: SyncJSON], syncSwitches: Bool) -> [String: SyncJSON] { storeCloudSync.preservingAccountSwitches(in: records, syncSwitches: syncSwitches) }
    func applyCloudRecords(_ records: [String: SyncJSON], switches: Bool) throws { try storeCloudSync.applyCloudRecords(records, switches: switches) }
    func promoteSyncedGodAccounts(_ known: Set<String>, source: AccountConfig) throws { try storeCloudSync.promoteSyncedGodAccounts(known, source: source) }
    func importCloudSnapshot(_ data: Data, sourceID: UUID) throws { try storeCloudSync.importCloudSnapshot(data, sourceID: sourceID) }
    func importCloudCatalog(_ catalog: SnapshotCatalog, sourceID: UUID) throws { try storeCloudSync.importCloudCatalog(catalog, sourceID: sourceID) }
    func updateInsightPreferences(_ value: QuotaInsightPreferences) { storeInsights.updateInsightPreferences(value) }
    func toggleFavorite(_ account: AccountConfig) { storeInsights.toggleFavorite(account) }
    var visibleInsightEvents: [QuotaInsightEvent] { storeInsights.visibleInsightEvents }
    var unreadInsightCount: Int { storeInsights.unreadInsightCount }
    func markInsightsRead() { storeInsights.markInsightsRead() }
    func insightMessage(_ event: QuotaInsightEvent) -> String { storeInsights.insightMessage(event) }
    func takeNextNotice(at date: Date? = nil) -> MenuBarNotice? { storeInsights.takeNextNotice(at: date) }
    func takeNextInsightNotice() -> (title: String, message: String)? { storeInsights.takeNextInsightNotice() }
    func nextNotice(at date: Date?, only kind: NoticeKind? = nil, insightOnly: Bool = false) -> MenuBarNotice? { storeInsights.nextNotice(at: date, only: kind, insightOnly: insightOnly) }
    func syncNoticeIssues() { storeInsights.syncNoticeIssues() }
    func updateNoticePreferences(_ value: NoticePreferences) { storeInsights.updateNoticePreferences(value) }
    var passiveNoticesAllowed: Bool { storeInsights.passiveNoticesAllowed }
    func passiveNoticesAllowed(at date: Date) -> Bool { storeInsights.passiveNoticesAllowed(at: date) }
    func updateInsights() { storeInsights.updateInsights() }
    func persistInsights() { storeInsights.persistInsights() }
    func setExpiryAlertsEnabled(_ enabled: Bool) { storeInsights.setExpiryAlertsEnabled(enabled) }
    func takeNextExpiryNotice(at date: Date? = nil) -> ExpiryNotice? { storeInsights.takeNextExpiryNotice(at: date) }
    func loadExpiryPreferences() { storeInsights.loadExpiryPreferences() }
}
