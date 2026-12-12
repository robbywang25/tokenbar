import AppKit
import Foundation
import TokenBarWidgetShared

@MainActor
final class StoreInsights {
    unowned let store: AppStore
    init(store: AppStore) { self.store = store }

    func updateInsightPreferences(_ value: QuotaInsightPreferences) {
        let old = store.insightPreferences
        let updated = value.normalized()
        guard old != updated else { return }
        store.insightPreferences = updated
        let previousNotices = store.noticePreferences
        if let noticeCenter = store.noticeCenter {
            var notices = store.noticePreferences
            if old.passiveNotices != store.insightPreferences.passiveNotices {
                if store.insightPreferences.passiveNotices { notices.enabled = true }
                notices.lowBalance = store.insightPreferences.passiveNotices; notices.newCycle = store.insightPreferences.passiveNotices
                notices.resetCardExpiry = store.insightPreferences.passiveNotices; notices.needsLogin = store.insightPreferences.passiveNotices
            }
            if old.quietStart != store.insightPreferences.quietStart || old.quietEnd != store.insightPreferences.quietEnd {
                notices.quietStart = store.insightPreferences.quietStart; notices.quietEnd = store.insightPreferences.quietEnd
            }
            if notices != noticeCenter.preferences { updateNoticePreferences(notices) }
        }
        guard !store.isDemo else { return }
        if let data = try? JSONEncoder().encode(store.insightPreferences) { store.defaults.set(data, forKey: "quotaInsightPreferences.v1") }
        if previousNotices == store.noticePreferences,
           old.thresholds != updated.thresholds || old.expiryHours != updated.expiryHours {
            store.onSavedStateChange?()
        }
    }
    func toggleFavorite(_ account: AccountConfig) {
        var value = store.insightPreferences
        if !value.favorites.insert(account.id).inserted { value.favorites.remove(account.id) }
        updateInsightPreferences(value)
    }
    var visibleInsightEvents: [QuotaInsightEvent] {
        guard !store.isDemo, !store.insightState.events.isEmpty else { return [] }
        let accountIDs = Set(store.accountRegistry.enabledAccounts.map(\.id))
        return store.insightState.events.filter { accountIDs.contains($0.accountID) }
    }
    var unreadInsightCount: Int {
        let readAt = store.insightState.readAt ?? .distantPast
        return visibleInsightEvents.filter { $0.createdAt > readAt }.count
    }
    func markInsightsRead() {
        guard unreadInsightCount > 0 else { return }
        store.insightState.readAt = Date()
        persistInsights()
    }
    func insightMessage(_ event: QuotaInsightEvent) -> String {
        let window = store.readingCache[event.accountID]?.reading?.windows.first { $0.id == event.windowID }
        return event.message(windowLabel: window?.label ?? "额度")
    }

    func takeNextNotice(at date: Date? = nil) -> MenuBarNotice? { nextNotice(at: date) }
    func nextNotice(at date: Date?, only kind: NoticeKind? = nil) -> MenuBarNotice? {
        guard !store.isDemo, !store.isRefreshing, !store.insightStateReadFailed else { return nil }
        // Direct expiry callers have no insight observations to prime. Once an
        // observation exists, its suppression must be durable before delivery.
        if !store.insightsPrimed && !store.insightState.events.isEmpty {
            guard store.noticeCenter.primeExisting(state: store.insightState, now: date ?? Date()) else {
                syncNoticeIssues(); return nil
            }
            let hadLegacyReceipts = !store.insightState.notified.isEmpty
            store.insightState.notified.removeAll(); store.insightsPrimed = true
            if hadLegacyReceipts { persistInsights() }
        }
        let zone = store.calendarTimeZoneID == "local" ? TimeZone.autoupdatingCurrent : TimeZone(identifier: store.calendarTimeZoneID) ?? .autoupdatingCurrent
        let result = store.noticeCenter.takeNext(accounts: store.accounts, readings: store.readings, insightState: store.insightState,
            insightPreferences: store.insightPreferences, now: date ?? Date(), timeZone: zone, only: kind, identity: store.accountRegistry.accountIdentityLabel)
        syncNoticeIssues()
        return result
    }
    func syncNoticeIssues() {
        if store.noticeCenter.readFailed { store.setIssue(.noticeReceiptsUnreadable, "菜单栏提醒记录未能读取，原文件已保留。") }
        else { store.clearIssue(.noticeReceiptsUnreadable) }
        if store.noticeCenter.writeFailed { store.setIssue(.noticeReceiptsWriteFailed, "菜单栏提醒记录未能保存到本机。") }
        else { store.clearIssue(.noticeReceiptsWriteFailed) }
    }
    func updateNoticePreferences(_ value: NoticePreferences) {
        guard store.noticePreferences != value.normalized() else { return }
        store.noticeCenter.updatePreferences(value, persist: !store.isDemo)
        store.noticePreferences = store.noticeCenter.preferences
        store.expiryAlertsEnabled = store.noticePreferences.useBeforeReset
        if !store.isDemo { store.onSavedStateChange?() }
    }
    var passiveNoticesAllowed: Bool {
        let date = Date()
        let zone = store.calendarTimeZoneID == "local" ? TimeZone.autoupdatingCurrent : TimeZone(identifier: store.calendarTimeZoneID) ?? .autoupdatingCurrent
        return store.noticeCenter.allowsDelivery(at: date, timeZone: zone)
    }
    func updateInsights() {
        guard !store.isDemo, !store.insightStateReadFailed else { return }
        let old = store.insightState
        // An empty list only proves deletion after a successful account file read or save.
        if !store.accounts.isEmpty || store.storePersistence.hasCompleteAccountList {
            let full = store.insightState.update(accounts: store.accounts, readings: store.readings,
                                                 preferences: store.insightPreferences, now: store.now)
            if full != store.issues.contains(where: { $0.key == .insightCapacity }) {
                if full { store.setIssue(.insightCapacity, "提醒记录已达上限，部分窗口的提醒可能延后。") }
                else { store.clearIssue(.insightCapacity) }
            }
        }
        if !store.insightsPrimed {
            if store.noticeCenter.primeExisting(state: store.insightState, now: store.now) { store.insightState.notified.removeAll(); store.insightsPrimed = true }
            syncNoticeIssues()
        }
        if old != store.insightState || store.issues.contains(where: { $0.key == .insightsWriteFailed }) { persistInsights() }
    }
    func persistInsights() {
        // Partially recovered accounts can still generate notices in memory.
        guard !store.isDemo, !store.insightStateReadFailed, !store.accountsReadFailed else { return }
        do { try store.insightState.validate(); try store.storePersistence.save(store.insightState, name: "quota-insights.json") }
        catch { store.setIssue(.insightsWriteFailed, "提醒记录未能保存到本机。") }
    }
    func setExpiryAlertsEnabled(_ enabled: Bool) {
        var value = store.noticePreferences
        value.useBeforeReset = enabled
        if enabled { value.enabled = true }
        updateNoticePreferences(value)
    }
    func loadExpiryPreferences() {
        store.expiryAlertsEnabled = store.defaults.object(forKey: AppStore.expiryEnabledKey) == nil ? true : store.defaults.bool(forKey: AppStore.expiryEnabledKey)
        if let noticeCenter = store.noticeCenter {
            noticeCenter.reloadPreferences(legacy: store.insightPreferences)
            store.noticePreferences = noticeCenter.preferences
            store.expiryAlertsEnabled = store.noticePreferences.useBeforeReset
        }
    }

}

extension QuotaInsightEvent {
    func message(windowLabel: String) -> String {
        switch kind {
        case .low: return windowLabel + "剩余 " + (remaining?.formatted(.number.precision(.fractionLength(0...1))) ?? "—") + "%（低于 " + (threshold.map { String($0) } ?? "—") + "%）"
        case .reset: return windowLabel + "已确认进入新周期"
        case .expiry: return "重置卡将于 " + (deadline?.formatted(date: .abbreviated, time: .shortened) ?? "未提供") + " 到期"
        case .authentication: return "需要重新登录额度来源"
        }
    }
}
