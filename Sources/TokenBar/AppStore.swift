import AppKit
import Combine
import Foundation
import ServiceManagement
import TokenBarWidgetShared

struct FileExportSession: Hashable {
    let id = UUID()
    let profileGeneration: Int
}

@MainActor
final class AppStore: ObservableObject {
    @Published var accounts: [AccountConfig] = [] {
        didSet {
            readingsStateGeneration &+= 1
            guard !readingCache.isEmpty else { return }
            let signatures = Dictionary(accounts.map { ($0.id, AccountEmail.sourceSignature($0)) }, uniquingKeysWith: { first, _ in first })
            let filtered = readingCache.filter { signatures[$0.key] == $0.value.sourceSignature }
            if filtered.count != readingCache.count { readingCache = filtered }
        }
    }
    @Published var snapshotSources: [SnapshotSource] = [] {
        didSet { readingsStateGeneration &+= 1 }
    }
    @Published var readingCache: [UUID: ReadingCache] = [:] {
        didSet {
            readingsStateGeneration &+= 1
            dashboardForecastCache.invalidate(previous: oldValue, current: readingCache)
        }
    }
    let dashboardForecastCache = DashboardForecastCache()
    private var readingsStateGeneration = 0
    private var cachedReadings: (stateGen: Int, backoffGen: Int, nowKey: TimeInterval, values: [UUID: AccountReading])?
    var readings: [UUID: AccountReading] {
        get {
            let backoff = refreshScheduler.backoff
            let nowKey = backoff.hasTimedDelays ? now.timeIntervalSinceReferenceDate : 0
            if let cached = cachedReadings,
               cached.stateGen == readingsStateGeneration,
               cached.backoffGen == backoff.generation,
               cached.nowKey == nowKey {
                return cached.values
            }
            var result = readingCache.compactMapValues(\.reading)
            if backoff.hasTimedDelays {
                for account in accounts where account.enabled {
                    if let seconds = refreshScheduler.remainingBackoff(for: account, at: now) {
                        result[account.id]?.detail = "暂停重试，约 \(seconds) 秒后再试"
                    }
                }
            }
            cachedReadings = (readingsStateGeneration, backoff.generation, nowKey, result)
            return result
        }
        set {
            let byID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var updated = readingCache
            for id in updated.keys where newValue[id] == nil && updated[id]?.reading != nil {
                updated[id]?.reading = nil
            }
            for (id, reading) in newValue {
                guard let account = byID[id] else { continue }
                let signature = AccountEmail.sourceSignature(account)
                if updated[id]?.sourceSignature != signature { updated[id] = ReadingCache(sourceSignature: signature) }
                // A bulk assignment compares each account once, preserving the
                // revisions (and prepared forecasts) of unchanged readings.
                if updated[id]?.reading != reading { updated[id]?.reading = reading }
            }
            readingCache = updated
        }
    }

    func setReading(_ reading: AccountReading, for account: AccountConfig) {
        let signature = AccountEmail.sourceSignature(account)
        if readingCache[account.id]?.sourceSignature != signature { readingCache[account.id] = ReadingCache(sourceSignature: signature) }
        readingCache[account.id]?.reading = reading
    }
    @Published var isRefreshing = false
    @Published var issues: [AppIssue] = []
    var errorMessage: String? { issues.first?.text }

    func setIssue(_ key: AppIssue.Key, _ text: String) {
        if let index = issues.firstIndex(where: { $0.key == key }) { issues[index] = AppIssue(key: key, text: text) }
        else { issues.append(AppIssue(key: key, text: text)) }
    }

    func clearIssue(_ key: AppIssue.Key) { issues.removeAll { $0.key == key } }
    @Published var lastRefresh: Date?
    @Published var refreshSeconds: Double = 10
    @Published var launchAtLogin = false
    @Published var now = Date()
    @Published var isDemo = false
    @Published var isPresentingFileExporter = false
    private var fileExportSessions: Set<FileExportSession> = []
    @Published var trendRange: QuotaHistoryRange = .hour
    @Published var insightPreferences = QuotaInsightPreferences()
    @Published var insightState = QuotaInsightState()
    @Published var noticePreferences = NoticePreferences()
    var noticeCenter: NoticeCenter!
    var insightStateReadFailed = false
    var insightsPrimed = false
    @Published var calendarTimeZoneID = "local"
    @Published var calendarCodingOnly = false
    @Published var calendarShowFiveHour = true
    @Published var calendarHideExpired = false
    // nil preserves the initial one-metric default; [] is an explicit opt-out.
    @Published var menuQuotaSelection: Set<String>?
    @Published var menuPresets: [MenuPreset] = []
    @Published var activeMenuPresetID: UUID?
    @Published var rememberedMenuMetrics: [MenuQuotaMetric] = []
    @Published var expiryAlertsEnabled = true
    @Published var showsAgentPrefix = true
    // Installed by the application delegate, never by isolated data tests.
    var onWidgetSnapshotChange: ((TokenBarWidgetSnapshot) -> Void)?
    var initialRestoreTask: Task<Void, Never>?
    var beforeRefresh: (() async -> Void)?
    var beforeSourceRefresh: ((UUID) async -> ProviderError?)?
    var onSavedStateChange: (() -> Void)?
    var godSourceID: UUID?
    var syncedSourceID: UUID?
    var preferences: UserDefaults { defaults.defaults }

    var accountsReadFailed = false
    var readingCacheMigrationBlocked = false
    var hasReadingCache = false
    var resetCalendarHistory = ResetCalendarHistory()
    var persistedResetCalendarHistory = ResetCalendarHistory()
    var resetCalendarHistoryReadFailed = false
    let client: ProviderClient
    private(set) var directory: URL
    private(set) var defaults: PreferenceStore
    private(set) var persistence: PersistenceStore
    let startsTimers: Bool
    private(set) var profileGeneration = 0
    private var isSwitchingProfile = false
    var cloudQuotaSources: [UUID: CloudQuotaSource] = [:]
    static let menuSelectionKey = "menuQuotaSelection.v1"
    static let menuMetricsKey = "menuQuotaMetrics.v1"
    static let agentPrefixKey = "showsAgentPrefix.v1"
    static let expiryEnabledKey = "expiryAlertsEnabled.v1"
    var revision = 0
    var isStopped = false
    var blockedQuotaSourceIDs: Set<UUID> = []
    var quotaSourceAuthorizationRevisions: [UUID: Int] = [:]
    var connecting = false
    var snapshotSourcesReadFailed = false

    lazy var accountRegistry = AccountRegistry(store: self)
    lazy var menuPresetsController = MenuPresetsController(store: self)
    lazy var menuBarPresenter = MenuBarPresenter(store: self)
    lazy var refreshScheduler = RefreshScheduler(store: self)
    lazy var storePersistence = StorePersistence(store: self)
    lazy var storeCloudSync = StoreCloudSync(store: self)
    lazy var storeInsights = StoreInsights(store: self)

    init(directory: URL? = nil, client: ProviderClient = ProviderClient(), startTimers: Bool = true, defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = PreferenceStore(defaults)
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TokenBar")
        persistence = PersistenceStore(directory: self.directory)
        startsTimers = startTimers
        loadProfileState()
        if startTimers {
            Task { [weak self] in await self?.recoverOAuthCredentials() }
            refreshScheduler.start()
        }
    }

    func recoverOAuthCredentials(for candidates: [AccountConfig]? = nil) async {
        guard !isStopped, !isDemo else { return }
        let ids = candidates.map { Set($0.map(\.id)) }
        let eligible = accounts.filter { $0.enabled && (ids?.contains($0.id) ?? true) }
        await client.recoverOAuthCredentials(accounts: eligible)
    }

    func switchProfile(to profile: StoreProfile) async { reloadProfile(profile) }

    // Logout must revoke access synchronously before its caller can use the store.
    func reloadProfile(_ profile: StoreProfile) {
        isSwitchingProfile = true
        initialRestoreTask = nil
        profileGeneration += 1
        revision += 1
        refreshScheduler.stop()
        beforeRefresh = nil; beforeSourceRefresh = nil; onSavedStateChange = nil
        if !isDemo {
            storePersistence.persistReadings()
            storePersistence.persistResetCalendarHistoryIfNeeded()
            storeInsights.persistInsights()
        }
        directory = profile.directory
        defaults = PreferenceStore(profile.defaults)
        persistence = PersistenceStore(directory: profile.directory)
        accounts = []; snapshotSources = []; readingCache = [:]; cloudQuotaSources = [:]
        godSourceID = nil; syncedSourceID = nil
        accountsReadFailed = false; snapshotSourcesReadFailed = false
        readingCacheMigrationBlocked = false; hasReadingCache = false
        resetCalendarHistory = ResetCalendarHistory(); persistedResetCalendarHistory = ResetCalendarHistory()
        resetCalendarHistoryReadFailed = false
        insightStateReadFailed = false; insightsPrimed = false
        insightPreferences = QuotaInsightPreferences(); insightState = QuotaInsightState()
        noticeCenter = nil; noticePreferences = NoticePreferences()
        blockedQuotaSourceIDs = []; quotaSourceAuthorizationRevisions = [:]
        menuQuotaSelection = nil; rememberedMenuMetrics = []
        isRefreshing = false; connecting = false; isDemo = false; isStopped = false
        issues = []; lastRefresh = nil; refreshSeconds = 10; now = Date()
        loadProfileState(cloudSources: profile.cloudSources, waitForCloud: profile.waitForInitialCloudApply)
        beforeSourceRefresh = profile.beforeSourceRefresh
        onSavedStateChange = profile.onSavedStateChange
        isSwitchingProfile = false
        if startsTimers { refreshScheduler.start() }
        publishWidgetSnapshot()
    }

    private func loadProfileState(cloudSources: [CloudQuotaSource] = [], waitForCloud: Bool = false) {
        menuPresetsController.prepareForProfileLoad()
        blockedQuotaSourceIDs = Set((defaults.stringArray(forKey: "blockedQuotaSourceIDs.v1") ?? []).compactMap(UUID.init(uuidString:)))
        trendRange = QuotaHistoryRange(rawValue: defaults.string(forKey: "trendRange.v1") ?? "") ?? .hour
        menuBarPresenter.loadMenuPreferences()
        storeInsights.loadExpiryPreferences()
        storePersistence.load()
        installCloudSources(cloudSources)
        accountRegistry.quarantineBlockedQuotaReadings()
        menuPresetsController.load(waitForCloud: waitForCloud)
        if let data = defaults.data(forKey: "quotaInsightPreferences.v1"), data.count <= 64 * 1024,
           let value = try? JSONDecoder().decode(QuotaInsightPreferences.self, from: data) { insightPreferences = value.normalized() }
        let insightFile = PersistenceFile<QuotaInsightState>(name: "quota-insights.json", validate: { try $0.validate() })
        switch persistence.load(insightFile) {
        case .missing: clearIssue(.insightsUnreadable)
        case .loaded(let value): insightState = value; clearIssue(.insightsUnreadable)
        case .unreadable: insightStateReadFailed = true; setIssue(.insightsUnreadable, "提醒记录未能读取，原文件已保留。")
        }
        noticeCenter = NoticeCenter(persistence: persistence, defaults: defaults.defaults, insightPreferences: insightPreferences, insightState: insightState)
        noticePreferences = noticeCenter.preferences
        expiryAlertsEnabled = noticePreferences.useBeforeReset
        if !insightState.notified.isEmpty {
            var legacy = insightState
            let notified = legacy.notified
            legacy.events.removeAll { !notified.contains($0.id) }
            if noticeCenter.primeExisting(state: legacy, now: now) {
                insightState.notified.removeAll()
                storeInsights.persistInsights()
            }
        }
        storeInsights.syncNoticeIssues()
        let saved = defaults.double(forKey: "refreshSeconds")
        if [10.0, 15, 30, 60, 120].contains(saved) { refreshSeconds = saved }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setTrendRange(_ range: QuotaHistoryRange) {
        guard !isStopped, range != trendRange else { return }
        trendRange = range
        if !isDemo { defaults.set(range.rawValue, forKey: "trendRange.v1") }
        revision += 1
        let generation = profileGeneration
        Task { [weak self] in
            guard let self, self.profileGeneration == generation else { return }
            await self.refreshScheduler.refresh(historyOnly: true)
        }
    }

    func beginFileExport(generation: Int) -> FileExportSession? {
        guard generation == profileGeneration, !isStopped else { return nil }
        let session = FileExportSession(profileGeneration: generation)
        fileExportSessions.insert(session)
        isPresentingFileExporter = true
        return session
    }

    @discardableResult
    func finishFileExport(_ session: FileExportSession) -> Bool {
        // A native panel can outlive its profile and its SwiftUI view.
        guard fileExportSessions.remove(session) != nil else { return false }
        isPresentingFileExporter = !fileExportSessions.isEmpty
        return session.profileGeneration == profileGeneration && !isStopped
    }

    func quotaProduct(for account: AccountConfig, reading: AccountReading) -> String? {
        if let product = reading.product { return product }
        switch account.provider {
        case .codex: return "codex"
        case .claude: return "claude"
        case .grok: return "grok"
        case .snapshot: return nil
        }
    }

    var visibleDashboardAccounts: [AccountConfig] {
        dashboardAccountList.groups.flatMap(\.accounts)
    }

    // Analysis also uses this projection; view filters are opt-in at the calendar UI.
    func calendarModel(at date: Date? = nil, codingOnly: Bool = false,
                       showFiveHour: Bool = true, hideExpired: Bool = false) -> ResetCalendarModel {
        ResetCalendarModel(accounts: accountRegistry.enabledAccounts, readings: readings, history: isDemo ? ResetCalendarHistory() : resetCalendarHistory,
                           now: date ?? now, codingOnly: codingOnly, showFiveHour: showFiveHour, hideExpired: hideExpired,
                           identity: accountRegistry.accountIdentityLabel)
    }

    static func exactCredits(_ value: Double) -> String {
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    static func compactCredits(_ value: Double) -> String {
        let divisor: Double
        let suffix: String
        if value >= 999_950 { divisor = 1_000_000; suffix = "m" }
        else if value >= 1_000 { divisor = 1_000; suffix = "k" }
        else { return exactCredits(value) }
        let text = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value / divisor)
        return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + suffix
    }

    static func sameConfiguredSource(_ first: AccountConfig, _ second: AccountConfig) -> Bool {
        guard first.provider == second.provider, first.method == second.method,
              first.location == second.location, first.sourceAccountID == second.sourceAccountID else { return false }
        // An HTTPS endpoint can select different accounts through each Bearer.
        // Its returned identity is checked after reading; the URL cannot prove duplication.
        if first.method == .snapshotURL { return false }
        if first.method == .snapshotSSH {
            return (first.sshHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines) ==
                (second.sshHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return true
    }

    func updateRefreshInterval(_ seconds: Double) {
        guard [10.0, 15, 30, 60, 120].contains(seconds), refreshSeconds != seconds else { return }
        refreshSeconds = seconds
        defaults.set(seconds, forKey: "refreshSeconds")
        refreshScheduler.schedulePoll()
        if !isDemo { onSavedStateChange?() }
    }

    func setCalendarTimeZone(_ identifier: String) {
        guard identifier != calendarTimeZoneID, identifier == "local" || TimeZone(identifier: identifier) != nil else { return }
        calendarTimeZoneID = identifier
        if !isDemo { defaults.set(identifier, forKey: "resetCalendarTimeZone.v1"); onSavedStateChange?() }
    }

    func setCalendarCodingOnly(_ enabled: Bool) {
        guard enabled != calendarCodingOnly else { return }
        calendarCodingOnly = enabled
        if !isDemo { defaults.set(enabled, forKey: "resetCalendarCodingOnly.v1") }
    }

    func setCalendarShowFiveHour(_ enabled: Bool) {
        guard enabled != calendarShowFiveHour else { return }
        calendarShowFiveHour = enabled
        if !isDemo { defaults.set(enabled, forKey: "resetCalendarShowFiveHour.v1") }
    }

    func setCalendarHideExpired(_ enabled: Bool) {
        guard enabled != calendarHideExpired else { return }
        calendarHideExpired = enabled
        if !isDemo { defaults.set(enabled, forKey: "resetCalendarHideExpired.v1") }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                launchAtLogin = SMAppService.mainApp.status == .enabled
                if enabled && !launchAtLogin { setIssue(.launchAtLoginFailed, "请在系统设置 → 登录项中允许 TokenBar。") }
                else { clearIssue(.launchAtLoginFailed) }
            } catch { setIssue(.launchAtLoginFailed, "登录启动设置未成功，请将应用移入 Applications 后重试。") }
        }
    }

    static let resetHistoryFile = PersistenceFile<ResetCalendarHistory>(
        name: ResetCalendarHistory.fileName, maximumBytes: ResetCalendarHistory.maximumStoredBytes)

    func publishWidgetSnapshot() {
        guard !isSwitchingProfile else { return }
        if !isDemo { onSavedStateChange?() }
        guard let publish = onWidgetSnapshotChange, let snapshot = widgetSnapshot() else { return }
        publish(snapshot)
    }

    func stop() {
        profileGeneration += 1
        isStopped = true
        revision += 1
        refreshScheduler.stop()
        onSavedStateChange = nil; onWidgetSnapshotChange = nil; beforeRefresh = nil; beforeSourceRefresh = nil
    }

    func loadDemo() {
        revision += 1; isDemo = true
        snapshotSources = []
        menuPresets = []; activeMenuPresetID = nil
        menuQuotaSelection = nil
        rememberedMenuMetrics = []
        let codex = AccountConfig(provider: .codex, name: "Personal", method: .localFile, location: "")
        let claude = AccountConfig(provider: .claude, name: "Work", method: .localFile, location: "")
        let grok = AccountConfig(provider: .grok, name: "Builder", method: .grokCLI, location: "")
        let base = Date()
        accounts = [codex, claude, grok]
        readings = [
            codex.id: AccountReading(status: .connected, checkedAt: base, lastSuccessAt: base,
                windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 32, resetsAt: base.addingTimeInterval(172800), startsAt: base.addingTimeInterval(-432000)),
                          QuotaWindow(id: "reserve", label: "每周", remainingPercent: 100, resetsAt: base.addingTimeInterval(345600), group: "reserve", model: "Luna")],
                credits: 24150.50, resetCardsAvailable: 2, resetCards: [ResetCard(status: "available", expiresAt: base.addingTimeInterval(864000))], name: "Personal", email: "personal@example.com"),
            claude.id: AccountReading(status: .connected, checkedAt: base, lastSuccessAt: base,
                windows: [QuotaWindow(id: "five", label: "5 小时", remainingPercent: 76, resetsAt: base.addingTimeInterval(7200)), QuotaWindow(id: "week", label: "每周", remainingPercent: 58, resetsAt: base.addingTimeInterval(259200))], email: "work@example.com"),
            grok.id: AccountReading(status: .connected, checkedAt: base, lastSuccessAt: base,
                windows: [QuotaWindow(id: "week", label: "每周", remainingPercent: 94, resetsAt: base.addingTimeInterval(36000), startsAt: base.addingTimeInterval(-568800))], email: "builder@example.com")
        ]
        menuBarPresenter.rememberMenuChoices(persist: false)
    }

    func exitDemo() {
        isSwitchingProfile = true
        let waitForCloud = menuPresetsController.waitingForInitialCloudApply
        let retainedCloudSources = Array(cloudQuotaSources.values)
        menuPresetsController.prepareForProfileLoad()
        revision += 1; isDemo = false; menuBarPresenter.loadMenuPreferences(); storeInsights.loadExpiryPreferences(); storePersistence.load()
        if !retainedCloudSources.isEmpty {
            installCloudSources(retainedCloudSources)
        }
        accountRegistry.quarantineBlockedQuotaReadings()
        menuPresetsController.load(waitForCloud: waitForCloud)
        isSwitchingProfile = false
        publishWidgetSnapshot()
    }

}
