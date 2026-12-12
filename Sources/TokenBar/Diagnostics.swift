import Foundation

final class Diagnostics: @unchecked Sendable {
    static let shared = Diagnostics()
    static let collectionLimit = 128

    enum Source: String {
        case codex, claude, grok, ssh, json, https, god

        init(account: AccountConfig, isGod: Bool) {
            if isGod { self = .god; return }
            switch account.provider {
            case .codex: self = .codex
            case .claude: self = .claude
            case .grok: self = .grok
            case .snapshot:
                switch account.method {
                case .snapshotSSH: self = .ssh
                case .snapshotURL: self = .https
                default: self = .json
                }
            }
        }
    }

    enum ErrorCategory: String {
        case none, rateLimited, needsAuth, awaitingClientRefresh, unavailable
        case invalidData, invalidConfiguration, duplicate, unsupported

        init(_ error: ProviderError?) {
            switch error {
            case nil: self = .none
            case .rateLimited?: self = .rateLimited
            case .needsAuth?, .unauthorized?: self = .needsAuth
            case .awaitingClientRefresh?: self = .awaitingClientRefresh
            case .unavailable?: self = .unavailable
            case .invalidData?: self = .invalidData
            case .invalidConfiguration?: self = .invalidConfiguration
            case .duplicate?: self = .duplicate
            case .unsupported?: self = .unsupported
            }
        }
    }

    struct Collection {
        let source: Source
        let method: ConnectionMethod?
        let durationMS: Double
        let status: ReadingStatus
        let error: ErrorCategory
    }

    struct PollingState {
        let interval: TimeInterval
        let nextPollIn: TimeInterval?
        let panelVisible: Bool
        let windowVisible: Bool
        let active: Bool
        let sleeping: Bool
    }

    struct Snapshot {
        let collections: [Collection]
        let collectionCount: Int
        let widgetReloads: Int
        let widgetWriteFailures: Int
        let widgetDeferred: Int
        let widgetMaxDelay: TimeInterval
    }

    private let lock = NSLock()
    private var collections: [Collection] = []
    private var nextIndex = 0
    private var collectionCount = 0
    private var widgetReloads = 0
    private var widgetWriteFailures = 0
    private var widgetDeferred = 0
    private var widgetMaxDelay: TimeInterval = 0

    var snapshot: Snapshot {
        lock.withLock {
            let ordered = Array(collections[nextIndex...] + collections[..<nextIndex])
            return Snapshot(collections: ordered, collectionCount: collectionCount,
                widgetReloads: widgetReloads, widgetWriteFailures: widgetWriteFailures, widgetDeferred: widgetDeferred, widgetMaxDelay: widgetMaxDelay)
        }
    }

    func recordCollection(account: AccountConfig, startedAt: TimeInterval, status: ReadingStatus,
                          error: ProviderError? = nil, isGod: Bool = false) {
        let entry = Collection(source: Source(account: account, isGod: isGod), method: isGod ? nil : account.method,
            durationMS: max(0, ProcessInfo.processInfo.systemUptime - startedAt) * 1_000,
            status: status, error: ErrorCategory(error))
        lock.withLock {
            collectionCount += 1
            if collections.count < Self.collectionLimit { collections.append(entry) }
            else {
                collections[nextIndex] = entry
                nextIndex = (nextIndex + 1) % Self.collectionLimit
            }
        }
    }

    func recordWidgetReload(delay: TimeInterval) {
        lock.withLock {
            widgetReloads += 1
            widgetMaxDelay = max(widgetMaxDelay, delay)
        }
    }

    func recordWidgetWriteFailure() {
        lock.withLock {
            widgetWriteFailures += 1
        }
    }

    func recordWidgetDeferral() {
        lock.withLock {
            widgetDeferred += 1
        }
    }

    @MainActor
    func report(persistence: PersistenceStore, polling: PollingState) -> String {
        let state = snapshot
        var lines = ["TokenBar 脱敏诊断（仅本次进程内存）",
            "poll interval_s=\(polling.interval) next_poll_s=\(polling.nextPollIn.map { String(max(0, $0)) } ?? "none") active=\(polling.active) sleeping=\(polling.sleeping)",
            "visibility panel=\(polling.panelVisible) window=\(polling.windowVisible)",
            "widget reloads=\(state.widgetReloads) write_failures=\(state.widgetWriteFailures) deferred=\(state.widgetDeferred) max_delay_s=\(state.widgetMaxDelay)",
            "collections total=\(state.collectionCount) retained=\(state.collections.count) limit=\(Self.collectionLimit)"]
        for entry in state.collections {
            lines.append("source=\(entry.source.rawValue) method=\(entry.method?.rawValue ?? "god") duration_ms=\(String(format: "%.1f", entry.durationMS)) status=\(entry.status.rawValue) error=\(entry.error.rawValue)")
        }
        // Never print arbitrary persistence keys, even if a caller supplied a sensitive filename.
        let knownFiles: Set<String> = ["accounts.json", "snapshot-sources.json", "reading-cache.json",
            "readings.json", "menu-readings.json", "account-emails.json", "reset-calendar-history.json",
            "notice-receipts.json", "quota-insights.json", "local-quota-history.json", "menu-presets.json", "cloud-sources.json",
            "cloud-relay-imports.json", "god-quotas.json", "synced-quotas.json"]
        for (index, name) in persistence.writeCounts.keys.sorted().enumerated() {
            let label = knownFiles.contains(name) ? name : "other-state-\(index + 1)"
            lines.append("state=\(label) writes=\(persistence.writeCounts[name, default: 0]) bytes=\(persistence.writeBytes[name, default: 0])")
        }
        return lines.joined(separator: "\n")
    }
}
