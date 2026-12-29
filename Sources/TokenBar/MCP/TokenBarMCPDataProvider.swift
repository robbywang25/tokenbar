import Foundation
import TokenBarWidgetShared

struct TokenBarMCPQuotaWindowDTO: Codable, Equatable, Sendable {
    var id: String
    var label: String
    var group: String
    var model: String?
    var remainingPercent: Double?
    var remaining: Double?
    var limit: Double?
    var unit: String
    var unlimited: Bool
    var startsAt: Date?
    var resetsAt: Date?
    var displayValue: String
}

struct TokenBarMCPAccountQuotaDTO: Codable, Equatable, Sendable {
    var accountID: String
    var provider: String
    var serviceLabel: String
    var displayName: String
    var enabled: Bool
    var status: String
    var rawStatus: String
    var freshness: String
    var planName: String?
    var checkedAt: Date?
    var lastSuccessAt: Date?
    var sourceCollectedAt: Date?
    var observationTime: Date?
    var reason: String?
    var detail: String
    var retryAt: Date?
    var credits: Double?
    var unlimitedCredits: Bool
    var resetCardsAvailable: Int?
    var windows: [TokenBarMCPQuotaWindowDTO]
    var sourceID: String
    var sourceKind: String
}

struct TokenBarMCPSourceDTO: Codable, Equatable, Sendable {
    var sourceID: String
    var name: String
    var provider: String
    var connectionMethod: String
    var enabled: Bool
    var accountCount: Int
    var freshCount: Int
    var staleCount: Int
    var lastSuccessAt: Date?
    var lastCheckedAt: Date?
    var status: String
    var failureReason: String?
}

struct TokenBarMCPHistoryPointDTO: Codable, Equatable, Sendable {
    var at: Date
    var remainingPercent: Double
    var connected: Bool
}

struct TokenBarMCPHistorySeriesDTO: Codable, Equatable, Sendable {
    var accountID: String
    var windowID: String
    var windowLabel: String
    var range: String
    var status: String
    var observedAt: Date?
    var totalUsed: Double?
    var coverageSeconds: Double
    var points: [TokenBarMCPHistoryPointDTO]
}

struct TokenBarMCPStatusDTO: Codable, Equatable, Sendable {
    var serverName: String
    var serverVersion: String
    var readOnly: Bool
    var mode: String
    var checkedAt: Date
    var totalAccounts: Int
    var enabledAccounts: Int
    var freshAccounts: Int
    var staleAccounts: Int
    var errorAccounts: Int
    var sourceCount: Int
    var issues: [String]
}

enum TokenBarMCPSanitizer {
    static let forbiddenJSONKeys: [String] = [
        "\"location\"",
        "\"sshHost\"",
        "\"email\"",
        "\"identityKey\"",
        "\"accessToken\"",
        "\"refreshToken\"",
        "\"idToken\"",
        "\"cookie\"",
        "\"cookies\"",
        "\"password\"",
        "\"tokenHash\"",
        "\"bearer\"",
        "\"authorization\""
    ]

    static func sanitizeDisplayName(_ rawName: String, fallbackService: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallbackService }
        if containsEmail(trimmed) || containsPathOrSecret(trimmed) {
            return fallbackService
        }
        return trimmed
    }

    static func sanitizeDetail(_ rawDetail: String) -> String {
        let trimmed = rawDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if containsPathOrSecret(trimmed) || containsEmail(trimmed) {
            return "已脱敏状态详情"
        }
        return trimmed
    }

    static func sanitizeWindow(_ window: QuotaWindow) -> TokenBarMCPQuotaWindowDTO? {
        // Reserve windows must never leak into MCP presentation.
        guard window.isVisibleInUI, window.group != "reserve" else { return nil }
        return TokenBarMCPQuotaWindowDTO(
            id: window.id,
            label: window.label,
            group: window.group,
            model: window.model,
            remainingPercent: window.remainingPercent,
            remaining: window.remaining,
            limit: window.limit,
            unit: window.unit,
            unlimited: window.unlimited,
            startsAt: window.startsAt,
            resetsAt: window.resetsAt,
            displayValue: window.displayValue
        )
    }

    static func sanitizeAccount(
        _ account: AccountConfig,
        reading: AccountReading?,
        at now: Date
    ) -> TokenBarMCPAccountQuotaDTO {
        let effectiveStatus: ReadingStatus
        let rawStatus: ReadingStatus
        let freshness: FreshnessLevel
        if let reading {
            rawStatus = reading.status
            effectiveStatus = reading.displayStatus(at: now)
            freshness = reading.freshnessLevel(at: now)
        } else {
            rawStatus = .notConfigured
            effectiveStatus = .notConfigured
            freshness = .stale
        }

        let visibleWindows = (reading?.visibleWindows ?? []).compactMap(sanitizeWindow)
        let sourceID = account.snapshotSourceID?.uuidString ?? "direct:\(account.id.uuidString)"
        let sourceKind = account.snapshotSourceID != nil ? "snapshot_source" : account.method.rawValue

        return TokenBarMCPAccountQuotaDTO(
            accountID: account.id.uuidString,
            provider: account.provider.rawValue,
            serviceLabel: account.displayService,
            displayName: sanitizeDisplayName(account.name, fallbackService: account.displayService),
            enabled: account.enabled,
            status: effectiveStatus.rawValue,
            rawStatus: rawStatus.rawValue,
            freshness: freshness.rawValue,
            planName: reading?.planName,
            checkedAt: reading?.checkedAt,
            lastSuccessAt: reading?.lastSuccessAt,
            sourceCollectedAt: reading?.sourceCollectedAt,
            observationTime: reading?.observationTime,
            reason: reading?.reason,
            detail: sanitizeDetail(reading?.detail ?? ""),
            retryAt: reading?.retryAt,
            credits: reading?.credits,
            unlimitedCredits: reading?.unlimitedCredits ?? false,
            resetCardsAvailable: reading?.resetCardsAvailable,
            windows: visibleWindows,
            sourceID: sourceID,
            sourceKind: sourceKind
        )
    }

    static func buildSources(
        accounts: [AccountConfig],
        readings: [UUID: AccountReading],
        snapshotSources: [SnapshotSource],
        at now: Date
    ) -> [TokenBarMCPSourceDTO] {
        var result: [TokenBarMCPSourceDTO] = []
        var ownedAccountIDs: Set<UUID> = []

        for source in snapshotSources {
            let owned = accounts.filter { source.owns($0) }
            for account in owned { ownedAccountIDs.insert(account.id) }
            let dtos = owned.map { sanitizeAccount($0, reading: readings[$0.id], at: now) }
            let freshCount = dtos.filter { $0.enabled && $0.freshness == FreshnessLevel.fresh.rawValue }.count
            let staleCount = dtos.filter { $0.enabled && $0.freshness != FreshnessLevel.fresh.rawValue }.count
            let lastSuccess = dtos.compactMap(\.lastSuccessAt).max()
            let lastChecked = dtos.compactMap(\.checkedAt).max()
            let failureReason = dtos.first(where: { $0.status != ReadingStatus.connected.rawValue })?.reason
                ?? (staleCount > 0 ? "stale" : nil)
            let status: String
            if dtos.isEmpty {
                status = "empty"
            } else if freshCount == dtos.filter(\.enabled).count && freshCount > 0 {
                status = "fresh"
            } else if freshCount > 0 {
                status = "partial_stale"
            } else {
                status = "stale"
            }
            result.append(TokenBarMCPSourceDTO(
                sourceID: source.id.uuidString,
                name: sanitizeDisplayName(source.connection.name, fallbackService: source.connection.displayService),
                provider: source.connection.provider.rawValue,
                connectionMethod: source.connection.method.rawValue,
                enabled: source.connection.enabled,
                accountCount: owned.count,
                freshCount: freshCount,
                staleCount: staleCount,
                lastSuccessAt: lastSuccess,
                lastCheckedAt: lastChecked,
                status: status,
                failureReason: failureReason
            ))
        }

        for account in accounts where !ownedAccountIDs.contains(account.id) {
            let dto = sanitizeAccount(account, reading: readings[account.id], at: now)
            let isFresh = dto.enabled && dto.freshness == FreshnessLevel.fresh.rawValue
            result.append(TokenBarMCPSourceDTO(
                sourceID: "direct:\(account.id.uuidString)",
                name: dto.displayName,
                provider: dto.provider,
                connectionMethod: account.method.rawValue,
                enabled: account.enabled,
                accountCount: 1,
                freshCount: isFresh ? 1 : 0,
                staleCount: dto.enabled && !isFresh ? 1 : 0,
                lastSuccessAt: dto.lastSuccessAt,
                lastCheckedAt: dto.checkedAt,
                status: isFresh ? "fresh" : dto.status,
                failureReason: isFresh ? nil : (dto.reason ?? dto.status)
            ))
        }

        return result
    }

    static func buildHistory(
        account: AccountConfig,
        reading: AccountReading?,
        localHistory: LocalQuotaHistory,
        windowID: String?,
        range: QuotaHistoryRange,
        at now: Date
    ) -> [TokenBarMCPHistorySeriesDTO] {
        guard let reading else { return [] }
        let projected = localHistory.projecting(reading, account: account, range: range, now: now)
        var seriesList: [TokenBarMCPHistorySeriesDTO] = []
        for window in projected.visibleWindows {
            if let windowID, !windowID.isEmpty, window.id != windowID { continue }
            guard let trend = window.usageTrend else { continue }
            let cutoff = now.addingTimeInterval(-range.duration)
            let filteredPoints = trend.balancePoints.filter { $0.at >= cutoff }
            let points = (filteredPoints.isEmpty ? trend.balancePoints : filteredPoints).map {
                TokenBarMCPHistoryPointDTO(at: $0.at, remainingPercent: $0.remaining, connected: $0.connect)
            }
            seriesList.append(TokenBarMCPHistorySeriesDTO(
                accountID: account.id.uuidString,
                windowID: window.id,
                windowLabel: window.label,
                range: range.rawValue,
                status: trend.status,
                observedAt: trend.observedAt,
                totalUsed: trend.totalUsed,
                coverageSeconds: trend.coverageSeconds,
                points: points
            ))
        }
        return seriesList
    }

    static func buildStatus(
        mode: String,
        accounts: [TokenBarMCPAccountQuotaDTO],
        sources: [TokenBarMCPSourceDTO],
        issues: [String],
        at now: Date
    ) -> TokenBarMCPStatusDTO {
        let enabled = accounts.filter(\.enabled)
        let fresh = enabled.filter { $0.freshness == FreshnessLevel.fresh.rawValue }
        let errorStatuses: Set<String> = [
            ReadingStatus.needsAuth.rawValue,
            ReadingStatus.unavailable.rawValue,
            ReadingStatus.invalidConfiguration.rawValue
        ]
        let errors = enabled.filter { errorStatuses.contains($0.status) }
        let stale = enabled.filter { $0.freshness != FreshnessLevel.fresh.rawValue }
        return TokenBarMCPStatusDTO(
            serverName: TokenBarMCPServer.serverName,
            serverVersion: TokenBarMCPServer.serverVersion,
            readOnly: true,
            mode: mode,
            checkedAt: now,
            totalAccounts: accounts.count,
            enabledAccounts: enabled.count,
            freshAccounts: fresh.count,
            staleAccounts: stale.count,
            errorAccounts: errors.count,
            sourceCount: sources.count,
            issues: issues.map(sanitizeDetail).filter { !$0.isEmpty }
        )
    }

    /// Scans a serialized JSON payload for any forbidden credential, cookie, token,
    /// email, reserve window, or local filesystem path leakage.
    static func detectSensitiveLeakage(in jsonString: String) -> [String] {
        var violations: [String] = []
        let lowered = jsonString.lowercased()
        for key in forbiddenJSONKeys {
            if lowered.contains(key.lowercased()) {
                violations.append("forbidden_key:\(key)")
            }
        }
        if lowered.contains("\"group\":\"reserve\"") || lowered.contains("\"group\": \"reserve\"") {
            violations.append("forbidden_window_group:reserve")
        }
        let secretMarkers = [
            "/users/",
            "/.codex/",
            "/.claude/",
            "bearer ",
            "tb_mcp_",
            "sk-live-",
            "sk-proj-",
            "eyjhbGci".lowercased(),
            "session_cookie"
        ]
        for marker in secretMarkers {
            if lowered.contains(marker) {
                violations.append("forbidden_marker:\(marker)")
            }
        }
        if containsEmail(jsonString) {
            violations.append("forbidden_pattern:email")
        }
        return violations
    }

    private static func containsEmail(_ text: String) -> Bool {
        text.range(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: .regularExpression) != nil
    }

    private static func containsPathOrSecret(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("/users/")
            || lowered.contains("/home/")
            || lowered.contains("~/.")
            || lowered.contains("bearer ")
            || lowered.contains("cookie")
            || lowered.contains("tb_mcp_")
            || lowered.contains("sk-")
            || lowered.contains("eyj")
    }
}

protocol TokenBarMCPDataProvider {
    var mode: String { get }
    func status(at now: Date) -> TokenBarMCPStatusDTO
    func listQuotas(providerFilter: String?, freshnessFilter: String?, includeDisabled: Bool, at now: Date) -> [TokenBarMCPAccountQuotaDTO]
    func accountQuota(accountID: String, at now: Date) -> TokenBarMCPAccountQuotaDTO?
    func quotaHistory(accountID: String, windowID: String?, range: QuotaHistoryRange, at now: Date) -> [TokenBarMCPHistorySeriesDTO]
    func listSources(at now: Date) -> [TokenBarMCPSourceDTO]
}

extension TokenBarMCPDataProvider {
    func filterQuotas(
        _ all: [TokenBarMCPAccountQuotaDTO],
        providerFilter: String?,
        freshnessFilter: String?,
        includeDisabled: Bool
    ) -> [TokenBarMCPAccountQuotaDTO] {
        all.filter { item in
            if !includeDisabled && !item.enabled { return false }
            if let providerFilter, !providerFilter.isEmpty {
                let target = providerFilter.lowercased()
                let matchesProvider = item.provider.lowercased() == target
                    || item.serviceLabel.lowercased().contains(target)
                if !matchesProvider { return false }
            }
            if let freshnessFilter, !freshnessFilter.isEmpty {
                if item.freshness.lowercased() != freshnessFilter.lowercased() { return false }
            }
            return true
        }
    }
}

/// Read-only persistence reader for headless `TokenBar mcp` processes.
/// Never touches CredentialStore or Keychain; reads only persisted quota snapshots.
final class LivePersistenceMCPDataProvider: TokenBarMCPDataProvider {
    let mode = "live_persistence"
    private let baseDirectory: URL

    init(baseDirectory: URL = TokenBarMCPConnectionStore.defaultBaseDirectory()) {
        self.baseDirectory = baseDirectory
    }

    private struct LoadedSnapshot {
        var accounts: [AccountConfig]
        var readings: [UUID: AccountReading]
        var snapshotSources: [SnapshotSource]
        var localHistory: LocalQuotaHistory
        var issues: [String]
    }

    private func loadSnapshot() -> LoadedSnapshot {
        let activeDir = TokenBarMCPActiveProfile.resolveDirectory(baseDirectory: baseDirectory)
        let persistence = PersistenceStore(directory: activeDir)
        var issues: [String] = []

        let accountsFile = PersistenceFile<[AccountConfig]>(name: "accounts.json")
        let accounts: [AccountConfig]
        switch persistence.load(accountsFile) {
        case .loaded(let loaded): accounts = loaded
        case .missing: accounts = []
        case .unreadable:
            accounts = []
            issues.append("账号配置未能读取")
        }

        let sourcesFile = PersistenceFile<[SnapshotSource]>(name: "snapshot-sources.json")
        let snapshotSources: [SnapshotSource]
        switch persistence.load(sourcesFile) {
        case .loaded(let loaded): snapshotSources = loaded
        case .missing: snapshotSources = []
        case .unreadable:
            snapshotSources = []
            issues.append("数据来源配置未能读取")
        }

        var readings: [UUID: AccountReading] = [:]
        switch persistence.load(ReadingCache.file) {
        case .loaded(let cache):
            for account in accounts {
                if let entry = cache[account.id.uuidString], let reading = entry.reading {
                    readings[account.id] = reading
                }
            }
        case .missing:
            break
        case .unreadable:
            issues.append("读数缓存未能读取")
        }

        let localHistory: LocalQuotaHistory
        switch persistence.load(LocalQuotaHistory.file) {
        case .loaded(let loaded): localHistory = loaded
        case .missing, .unreadable: localHistory = LocalQuotaHistory()
        }

        return LoadedSnapshot(
            accounts: accounts,
            readings: readings,
            snapshotSources: snapshotSources,
            localHistory: localHistory,
            issues: issues
        )
    }

    func status(at now: Date) -> TokenBarMCPStatusDTO {
        let snap = loadSnapshot()
        let quotas = snap.accounts.map { TokenBarMCPSanitizer.sanitizeAccount($0, reading: snap.readings[$0.id], at: now) }
        let sources = TokenBarMCPSanitizer.buildSources(accounts: snap.accounts, readings: snap.readings, snapshotSources: snap.snapshotSources, at: now)
        return TokenBarMCPSanitizer.buildStatus(mode: mode, accounts: quotas, sources: sources, issues: snap.issues, at: now)
    }

    func listQuotas(providerFilter: String?, freshnessFilter: String?, includeDisabled: Bool, at now: Date) -> [TokenBarMCPAccountQuotaDTO] {
        let snap = loadSnapshot()
        let all = snap.accounts.map { TokenBarMCPSanitizer.sanitizeAccount($0, reading: snap.readings[$0.id], at: now) }
        return filterQuotas(all, providerFilter: providerFilter, freshnessFilter: freshnessFilter, includeDisabled: includeDisabled)
    }

    func accountQuota(accountID: String, at now: Date) -> TokenBarMCPAccountQuotaDTO? {
        guard let uuid = UUID(uuidString: accountID) else { return nil }
        let snap = loadSnapshot()
        guard let account = snap.accounts.first(where: { $0.id == uuid }) else { return nil }
        return TokenBarMCPSanitizer.sanitizeAccount(account, reading: snap.readings[account.id], at: now)
    }

    func quotaHistory(accountID: String, windowID: String?, range: QuotaHistoryRange, at now: Date) -> [TokenBarMCPHistorySeriesDTO] {
        guard let uuid = UUID(uuidString: accountID) else { return [] }
        let snap = loadSnapshot()
        guard let account = snap.accounts.first(where: { $0.id == uuid }) else { return [] }
        return TokenBarMCPSanitizer.buildHistory(
            account: account,
            reading: snap.readings[account.id],
            localHistory: snap.localHistory,
            windowID: windowID,
            range: range,
            at: now
        )
    }

    func listSources(at now: Date) -> [TokenBarMCPSourceDTO] {
        let snap = loadSnapshot()
        return TokenBarMCPSanitizer.buildSources(accounts: snap.accounts, readings: snap.readings, snapshotSources: snap.snapshotSources, at: now)
    }
}

/// In-memory AppStore adapter ensuring 100% parity between the TokenBar app UI and MCP output.
final class AppStoreMCPDataProvider: TokenBarMCPDataProvider {
    let mode = "app_store"
    private let accounts: [AccountConfig]
    private let readings: [UUID: AccountReading]
    private let snapshotSources: [SnapshotSource]
    private let localHistory: LocalQuotaHistory
    private let issues: [String]

    @MainActor
    init(store: AppStore) {
        self.accounts = store.accounts
        self.readings = store.readings
        self.snapshotSources = store.snapshotSources
        self.localHistory = store.localHistory
        self.issues = store.issues.map(\.text)
    }

    func status(at now: Date) -> TokenBarMCPStatusDTO {
        let quotas = accounts.map { TokenBarMCPSanitizer.sanitizeAccount($0, reading: readings[$0.id], at: now) }
        let sources = TokenBarMCPSanitizer.buildSources(accounts: accounts, readings: readings, snapshotSources: snapshotSources, at: now)
        return TokenBarMCPSanitizer.buildStatus(mode: mode, accounts: quotas, sources: sources, issues: issues, at: now)
    }

    func listQuotas(providerFilter: String?, freshnessFilter: String?, includeDisabled: Bool, at now: Date) -> [TokenBarMCPAccountQuotaDTO] {
        let all = accounts.map { TokenBarMCPSanitizer.sanitizeAccount($0, reading: readings[$0.id], at: now) }
        return filterQuotas(all, providerFilter: providerFilter, freshnessFilter: freshnessFilter, includeDisabled: includeDisabled)
    }

    func accountQuota(accountID: String, at now: Date) -> TokenBarMCPAccountQuotaDTO? {
        guard let uuid = UUID(uuidString: accountID),
              let account = accounts.first(where: { $0.id == uuid }) else { return nil }
        return TokenBarMCPSanitizer.sanitizeAccount(account, reading: readings[account.id], at: now)
    }

    func quotaHistory(accountID: String, windowID: String?, range: QuotaHistoryRange, at now: Date) -> [TokenBarMCPHistorySeriesDTO] {
        guard let uuid = UUID(uuidString: accountID),
              let account = accounts.first(where: { $0.id == uuid }) else { return [] }
        return TokenBarMCPSanitizer.buildHistory(
            account: account,
            reading: readings[account.id],
            localHistory: localHistory,
            windowID: windowID,
            range: range,
            at: now
        )
    }

    func listSources(at now: Date) -> [TokenBarMCPSourceDTO] {
        TokenBarMCPSanitizer.buildSources(accounts: accounts, readings: readings, snapshotSources: snapshotSources, at: now)
    }
}

/// Deterministic 2-source synthetic fixture (fresh Codex Pro vs stale Claude Max)
/// with intentional sensitive fields (location, sshHost, email, reserve window) to prove sanitization.
final class SyntheticTokenBarMCPDataProvider: TokenBarMCPDataProvider {
    let mode = "synthetic"
    static let codexAccountID = UUID(uuidString: "11111111-2222-3333-4444-555555555501")!
    static let claudeAccountID = UUID(uuidString: "11111111-2222-3333-4444-555555555502")!
    static let claudeSnapshotSourceID = UUID(uuidString: "99999999-8888-7777-6666-555555555502")!

    private func buildFixture(at now: Date) -> (accounts: [AccountConfig], readings: [UUID: AccountReading], sources: [SnapshotSource]) {
        let codexAccount = AccountConfig(
            id: Self.codexAccountID,
            provider: .codex,
            name: "Codex Pro",
            method: .localFile,
            location: "/Users/synthetic-secret/.codex/auth.json",
            sourceAccountID: "syn-codex-01",
            enabled: true,
            sshHost: "root@synthetic-internal.local",
            serviceLabel: "Codex Pro"
        )
        let codexTrend = QuotaUsageTrend(
            status: "ready",
            from: now.addingTimeInterval(-3_600),
            to: now,
            bucketSeconds: 300,
            balancePoints: [
                QuotaBalancePoint(at: now.addingTimeInterval(-3_000), remaining: 94, connect: false),
                QuotaBalancePoint(at: now.addingTimeInterval(-1_800), remaining: 88, connect: true),
                QuotaBalancePoint(at: now.addingTimeInterval(-20), remaining: 82, connect: true)
            ],
            totalUsed: 12,
            coverageSeconds: 2_980,
            observedAt: now.addingTimeInterval(-20)
        )
        let codexReading = AccountReading(
            status: .connected,
            checkedAt: now.addingTimeInterval(-15),
            lastSuccessAt: now.addingTimeInterval(-20),
            windows: [
                QuotaWindow(
                    id: "codex-5h",
                    label: "5 小时窗口",
                    remainingPercent: 82,
                    resetsAt: now.addingTimeInterval(3 * 3_600),
                    startsAt: now.addingTimeInterval(-2 * 3_600),
                    group: "default",
                    usageTrend: codexTrend
                ),
                QuotaWindow(
                    id: "codex-7d",
                    label: "7 天窗口",
                    remainingPercent: 64,
                    resetsAt: now.addingTimeInterval(5 * 86_400),
                    startsAt: now.addingTimeInterval(-2 * 86_400),
                    group: "default"
                ),
                QuotaWindow(
                    id: "codex-reserve-hidden",
                    label: "Reserve Hidden",
                    remainingPercent: 100,
                    group: "reserve"
                )
            ],
            credits: 12.5,
            name: "codex-secret@example.com",
            email: "codex-secret@example.com",
            detail: "正常同步",
            identityKey: "sha256:synthetic-codex-identity",
            planName: "Pro",
            sourceCollectedAt: now.addingTimeInterval(-25),
            sourceCollectedAtPresent: true
        )

        let claudeSourceConnection = AccountConfig(
            id: Self.claudeSnapshotSourceID,
            provider: .snapshot,
            name: "Claude Max Remote",
            method: .snapshotSSH,
            location: "/Users/synthetic-secret/.claude/.credentials.json",
            enabled: true,
            sshHost: "admin@claude-relay.internal",
            serviceLabel: "Claude Max"
        )
        let claudeSource = SnapshotSource(connection: claudeSourceConnection)
        let claudeAccount = AccountConfig(
            id: Self.claudeAccountID,
            provider: .claude,
            name: "Claude Max",
            method: .snapshotSSH,
            location: "/Users/synthetic-secret/.claude/.credentials.json",
            sourceAccountID: "syn-claude-01",
            enabled: true,
            sshHost: "admin@claude-relay.internal",
            serviceLabel: "Claude Max",
            snapshotSourceID: Self.claudeSnapshotSourceID
        )
        let claudeTrend = QuotaUsageTrend(
            status: "stale",
            from: now.addingTimeInterval(-3_600),
            to: now,
            bucketSeconds: 300,
            balancePoints: [
                QuotaBalancePoint(at: now.addingTimeInterval(-2_400), remaining: 50, connect: false),
                QuotaBalancePoint(at: now.addingTimeInterval(-900), remaining: 41, connect: true)
            ],
            totalUsed: 9,
            coverageSeconds: 1_500,
            observedAt: now.addingTimeInterval(-900)
        )
        let claudeReading = AccountReading(
            status: .connected,
            checkedAt: now.addingTimeInterval(-30),
            lastSuccessAt: now.addingTimeInterval(-900),
            windows: [
                QuotaWindow(
                    id: "claude-5h",
                    label: "5 小时窗口",
                    remainingPercent: 41,
                    resetsAt: now.addingTimeInterval(2 * 3_600),
                    startsAt: now.addingTimeInterval(-3 * 3_600),
                    group: "default",
                    usageTrend: claudeTrend
                ),
                QuotaWindow(
                    id: "claude-reserve-hidden",
                    label: "Reserve Hidden",
                    remainingPercent: 99,
                    group: "reserve"
                )
            ],
            name: "claude-secret@example.com",
            email: "claude-secret@example.com",
            detail: "源数据已超过 15 分钟未刷新",
            identityKey: "sha256:synthetic-claude-identity",
            planName: "Max",
            sourceCollectedAt: now.addingTimeInterval(-960),
            sourceCollectedAtPresent: true,
            reason: "source_stale"
        )

        return (
            accounts: [codexAccount, claudeAccount],
            readings: [Self.codexAccountID: codexReading, Self.claudeAccountID: claudeReading],
            sources: [claudeSource]
        )
    }

    func status(at now: Date) -> TokenBarMCPStatusDTO {
        let fixture = buildFixture(at: now)
        let quotas = fixture.accounts.map { TokenBarMCPSanitizer.sanitizeAccount($0, reading: fixture.readings[$0.id], at: now) }
        let sources = TokenBarMCPSanitizer.buildSources(accounts: fixture.accounts, readings: fixture.readings, snapshotSources: fixture.sources, at: now)
        return TokenBarMCPSanitizer.buildStatus(mode: mode, accounts: quotas, sources: sources, issues: [], at: now)
    }

    func listQuotas(providerFilter: String?, freshnessFilter: String?, includeDisabled: Bool, at now: Date) -> [TokenBarMCPAccountQuotaDTO] {
        let fixture = buildFixture(at: now)
        let all = fixture.accounts.map { TokenBarMCPSanitizer.sanitizeAccount($0, reading: fixture.readings[$0.id], at: now) }
        return filterQuotas(all, providerFilter: providerFilter, freshnessFilter: freshnessFilter, includeDisabled: includeDisabled)
    }

    func accountQuota(accountID: String, at now: Date) -> TokenBarMCPAccountQuotaDTO? {
        guard let uuid = UUID(uuidString: accountID) else { return nil }
        let fixture = buildFixture(at: now)
        guard let account = fixture.accounts.first(where: { $0.id == uuid }) else { return nil }
        return TokenBarMCPSanitizer.sanitizeAccount(account, reading: fixture.readings[account.id], at: now)
    }

    func quotaHistory(accountID: String, windowID: String?, range: QuotaHistoryRange, at now: Date) -> [TokenBarMCPHistorySeriesDTO] {
        guard let uuid = UUID(uuidString: accountID) else { return [] }
        let fixture = buildFixture(at: now)
        guard let account = fixture.accounts.first(where: { $0.id == uuid }) else { return [] }
        return TokenBarMCPSanitizer.buildHistory(
            account: account,
            reading: fixture.readings[account.id],
            localHistory: LocalQuotaHistory(),
            windowID: windowID,
            range: range,
            at: now
        )
    }

    func listSources(at now: Date) -> [TokenBarMCPSourceDTO] {
        let fixture = buildFixture(at: now)
        return TokenBarMCPSanitizer.buildSources(accounts: fixture.accounts, readings: fixture.readings, snapshotSources: fixture.sources, at: now)
    }
}
