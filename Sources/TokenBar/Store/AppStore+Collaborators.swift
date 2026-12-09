import Foundation
import TokenBarWidgetShared

extension AppStore {
    func accountEmail(_ account: AccountConfig) -> String? { accountRegistry.accountEmail(account) }
    func setQuotaSourceAuthorization(_ sourceID: UUID, allowed: Bool) { accountRegistry.setQuotaSourceAuthorization(sourceID, allowed: allowed) }
    func rememberAccountEmails() { accountRegistry.rememberAccountEmails() }
    @discardableResult
    func reconcileSnapshotAccounts(_ catalogs: [UUID: SnapshotCatalog]) -> Bool { accountRegistry.reconcileSnapshotAccounts(catalogs) }
    @discardableResult
    func remove(_ config: AccountConfig) -> Error? { accountRegistry.remove(config) }
    func connectLocalAccounts() async { await accountRegistry.connectLocalAccounts() }
    func selectMenuPreset(id: UUID) { menuPresetsController.select(id: id) }
    func rememberMenuReadings() { menuBarPresenter.rememberMenuReadings() }
    func rememberMenuChoices(persist: Bool = true) { menuBarPresenter.rememberMenuChoices(persist: persist) }
    func refresh(historyOnly: Bool = false, bypassBackoff: Bool = true) async { await refreshScheduler.refresh(historyOnly: historyOnly, bypassBackoff: bypassBackoff) }
    func recordResetHistory(account: AccountConfig, previous: AccountReading?, next: AccountReading) { storePersistence.recordResetHistory(account: account, previous: previous, next: next) }
    @discardableResult
    func persistResetCalendarHistoryIfNeeded() -> Bool { storePersistence.persistResetCalendarHistoryIfNeeded() }
    func save<T: Encodable>(_ value: T, name: String) throws { try storePersistence.save(value, name: name) }
    @discardableResult
    func persistReadings() -> Bool { storePersistence.persistReadings() }
    func cloudKey(_ account: AccountConfig) -> String { storeCloudSync.cloudKey(account) }
    func exportCloudRecords() throws -> [String: SyncJSON] { try storeCloudSync.exportCloudRecords() }
    func preservingAccountSwitches(in records: [String: SyncJSON], syncSwitches: Bool) -> [String: SyncJSON] { storeCloudSync.preservingAccountSwitches(in: records, syncSwitches: syncSwitches) }
    func applyCloudRecords(_ records: [String: SyncJSON], switches: Bool) throws { try storeCloudSync.applyCloudRecords(records, switches: switches) }
    func promoteSyncedGodAccounts(_ known: Set<String>, source: AccountConfig) throws { try storeCloudSync.promoteSyncedGodAccounts(known, source: source) }
    func takeNextNotice(at date: Date? = nil) -> MenuBarNotice? { storeInsights.takeNextNotice(at: date) }
    var passiveNoticesAllowed: Bool { storeInsights.passiveNoticesAllowed }
    func updateInsights() { storeInsights.updateInsights() }
}
