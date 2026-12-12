import Foundation

struct AppIssue: Identifiable, Equatable {
    enum Key: String {
        case menuPresetsUnreadable, menuPresetsWriteFailed
        case accountsUnreadable, accountsWriteFailed, accountLimit
        case snapshotSourcesUnreadable, snapshotSourcesWriteFailed
        case readingCacheUnreadable, readingCacheWriteFailed
        case legacyReadingsUnreadable, legacyMenuReadingsUnreadable, legacyAccountEmailsUnreadable
        case resetHistoryUnreadable, resetHistoryWriteFailed
        case insightsUnreadable, insightsWriteFailed, insightCapacity
        case noticeReceiptsUnreadable, noticeReceiptsWriteFailed
        case localHistoryUnreadable, localHistoryWriteFailed
        case launchAtLoginFailed, localConnectionFailed
    }
    let key: Key
    let text: String
    var id: Key { key }

    static let accountsUnreadableMessage = "账号配置未能读取，原文件已保留，暂不保存账号改动。"
}

enum AccountMutationError: LocalizedError {
    case accountsUnreadable
    var errorDescription: String? { AppIssue.accountsUnreadableMessage }
}
