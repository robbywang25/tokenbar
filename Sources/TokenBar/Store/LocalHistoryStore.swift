import Foundation

extension AppStore {
    private static let localHistoryKey = "localQuotaHistoryEnabled.v1"

    func loadLocalHistory() {
        localHistory = LocalQuotaHistory()
        localHistoryDirty = false
        localHistoryLastWrite = nil
        localHistoryBlocked = false
        localHistoryEnabled = defaults.bool(forKey: Self.localHistoryKey)
        dashboardForecastCache.reset()
        switch persistence.load(LocalQuotaHistory.file) {
        case .missing: break
        case .loaded(let history):
            localHistory = history
            localHistory.interrupt()
            localHistoryDirty = localHistory.prune(before: now.addingTimeInterval(-QuotaHistoryRange.week.duration))
            flushLocalHistory()
        case .unreadable:
            localHistoryBlocked = true
            setIssue(.localHistoryUnreadable, "本机趋势记录未能读取，原文件已保留。")
        }
    }

    func setLocalHistoryEnabled(_ enabled: Bool) {
        guard !isDemo, !isStopped, enabled != localHistoryEnabled, !enabled || !localHistoryBlocked else { return }
        if !enabled {
            localHistory.interrupt()
            flushLocalHistory()
        }
        localHistoryEnabled = enabled
        defaults.set(enabled, forKey: Self.localHistoryKey)
        dashboardForecastCache.reset()
        if enabled {
            for account in accounts where account.enabled {
                if let reading = readingCache[account.id]?.reading { sampleLocalHistory(reading, for: account) }
            }
            flushLocalHistory()
        }
    }

    func sampleLocalHistory(_ reading: AccountReading, for account: AccountConfig) {
        guard localHistoryEnabled, !isDemo, !isStopped, !localHistoryBlocked, !accountsReadFailed, account.provider != .snapshot else { return }
        if localHistory.record(reading, account: account, now: now) { localHistoryDirty = true }
    }

    func presentationReading(for account: AccountConfig, range: QuotaHistoryRange? = nil) -> AccountReading? {
        guard let reading = readings[account.id] else { return nil }
        if isDemo { return DemoTrend.project(reading, range: range ?? trendRange) }
        guard localHistoryEnabled, !localHistoryBlocked else { return reading }
        return localHistory.projecting(reading, account: account, range: range ?? trendRange, now: now)
    }

    func removeLocalHistory(for id: UUID) {
        guard !isDemo, !localHistoryBlocked else { return }
        if localHistory.prune(before: now.addingTimeInterval(-QuotaHistoryRange.week.duration), excluding: id) {
            localHistoryDirty = true
            flushLocalHistory()
        }
    }

    func clearLocalHistory() {
        guard !isDemo, !isStopped, !localHistoryBlocked else { return }
        do {
            try persistence.remove(LocalQuotaHistory.file)
            localHistory = LocalQuotaHistory()
            localHistoryDirty = false
            localHistoryLastWrite = nil
            dashboardForecastCache.reset()
            objectWillChange.send()
            clearIssue(.localHistoryWriteFailed)
        } catch { setIssue(.localHistoryWriteFailed, "本机趋势记录未能清除。") }
    }

    func flushLocalHistory(ifDue: Bool = false) {
        guard !isDemo, !localHistoryBlocked, localHistoryDirty || !localHistory.series.isEmpty else { return }
        if ifDue, let write = localHistoryLastWrite, (0..<300).contains(now.timeIntervalSince(write)) { return }
        if localHistory.prune(before: now.addingTimeInterval(-QuotaHistoryRange.week.duration)) { localHistoryDirty = true }
        guard localHistoryDirty else { return }
        do {
            if localHistory.series.isEmpty { try persistence.remove(LocalQuotaHistory.file) }
            else { try persistence.save(localHistory, to: LocalQuotaHistory.file) }
            localHistoryLastWrite = now
            localHistoryDirty = false
            clearIssue(.localHistoryWriteFailed)
        } catch {
            localHistoryLastWrite = now
            setIssue(.localHistoryWriteFailed, "本机趋势记录未能保存，稍后重试。")
        }
    }
}
