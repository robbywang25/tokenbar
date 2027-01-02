import SwiftUI
import AppKit
import TokenBarWidgetShared

private struct DashboardCountdownsPausedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var dashboardCountdownsPaused: Bool {
        get { self[DashboardCountdownsPausedKey.self] }
        set { self[DashboardCountdownsPausedKey.self] = newValue }
    }
}

enum DashboardSection: String {
    case accounts, calendar, analysis

    func panelSize(available: CGSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)) -> CGSize {
        switch self {
        case .accounts: return CGSize(width: 440, height: 620)
        case .calendar, .analysis: return CGSize(width: min(980, available.width - 40), height: min(800, available.height - 50))
        }
    }
}

struct WindowAnalysisTarget: Hashable {
    let accountID: UUID
    let window: QuotaWindowSemantics

    var selection: QuotaAnalysisSelection {
        QuotaAnalysisSelection(accountID: accountID.uuidString, windowKey: window.selectionKey)
    }
}

private enum DashboardDestination {
    case settings, mcpSettings, reminders
    case windowAnalysis(WindowAnalysisTarget)

    var title: String {
        switch self {
        case .settings: return "设置"
        case .mcpSettings: return "MCP 与 Agent 接入"
        case .reminders: return "提醒"
        case .windowAnalysis: return "用量分析"
        }
    }
}

struct DashboardView: View {
    @ObservedObject var store: AppStore
    var cloud: GodWorkspace?
    var panel: DashboardPanelState?
    var initialSection: DashboardSection = .accounts
    var fillsWindow: Bool = false
    var onPanelSizeChange: (CGSize) -> Void = { _ in }

    static func accountPresentation(for account: AccountConfig, product: String? = nil) -> (symbol: String, color: Color) {
        DashboardAccountCard.accountPresentation(for: account, product: product)
    }

    var body: some View {
        ProfileDashboardView(store: store, cloud: cloud, panel: panel, initialSection: initialSection,
                             fillsWindow: fillsWindow, onPanelSizeChange: onPanelSizeChange)
            // The store survives sign-in and logout; its drafts must not.
            .id(store.profileGeneration)
            .id(store.isDemo)
    }
}

private struct ProfileDashboardView: View {
    @ObservedObject var store: AppStore
    var cloud: GodWorkspace?
    var panel: DashboardPanelState?
    var fillsWindow: Bool
    var onPanelSizeChange: (CGSize) -> Void
    private let generation: Int
    @State private var showingConnection = false
    @State private var destination: DashboardDestination?
    @FocusState private var focusedWindow: WindowAnalysisTarget?
    @State private var expandedAccounts: Set<UUID> = []
    @State private var accountScroll = DashboardScrollPosition()
    @State private var collapsedProviders: Set<String> = []
    @State private var accountSearch: String?
    @State private var selectedTab: DashboardSection
    @State private var calendarDate = Date()
    @State private var accountPendingRemoval: AccountConfig?
    @State private var sourcePendingDisconnect: SnapshotSource?

    init(store: AppStore, cloud: GodWorkspace? = nil, panel: DashboardPanelState? = nil,
         initialSection: DashboardSection = .accounts, fillsWindow: Bool = false,
         onPanelSizeChange: @escaping (CGSize) -> Void = { _ in }) {
        self.store = store
        self.generation = store.profileGeneration
        self.cloud = cloud
        self.panel = panel
        self.fillsWindow = fillsWindow
        self._selectedTab = State(initialValue: panel?.section ?? initialSection)
        self._expandedAccounts = State(initialValue: panel?.expandedAccounts ?? [])
        self.onPanelSizeChange = onPanelSizeChange
    }

    var body: some View {
        let available = panel?.availableScreenSize ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let baseSize = selectedTab.panelSize(available: available)
        let presentedSize: CGSize = switch destination {
        case .windowAnalysis: DashboardSection.analysis.panelSize(available: available)
        case .settings, .mcpSettings, .reminders: DashboardSection.accounts.panelSize(available: available)
        case nil: baseSize
        }
        let backgroundSize = CGSize(width: min(baseSize.width, presentedSize.width), height: min(baseSize.height, presentedSize.height))
        let content = ZStack {
            dashboard
                // Keep the account list's scroll view and its original wrapping
                // width while a window analysis uses the larger panel.
                .frame(width: fillsWindow ? nil : backgroundSize.width, height: fillsWindow ? nil : backgroundSize.height)
                .frame(maxWidth: fillsWindow ? .infinity : nil, maxHeight: fillsWindow ? .infinity : nil)
                .disabled(destination != nil)
                .allowsHitTesting(destination == nil)
                .accessibilityHidden(destination != nil)
            if let destination {
                destinationView(destination)
            }
        }
        Group {
            if fillsWindow {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content.frame(width: presentedSize.width, height: presentedSize.height)
            }
        }
        .background(PanelStyle.background)
        .tint(PanelStyle.tint)
        .onChange(of: presentedSize, initial: true) { _, size in
            if !fillsWindow { onPanelSizeChange(size) }
        }
        .onChange(of: selectedTab) { _, section in panel?.section = section }
        .onChange(of: expandedAccounts) { _, _ in panel?.expandedAccounts = expandedAccounts }
        .sheet(isPresented: $showingConnection) {
            ConnectView(store: store)
        }
        .confirmationDialog(
            "移除此账号？",
            isPresented: Binding(get: { accountPendingRemoval != nil }, set: { if !$0 { accountPendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            if let account = accountPendingRemoval {
                Button("移除账号", role: .destructive) {
                    accountPendingRemoval = nil
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    store.accountRegistry.remove(account)
                }
                Button("改为关闭此账号") {
                    accountPendingRemoval = nil
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    store.accountRegistry.setAccountEnabled(account, enabled: false)
                }
            }
            Button("取消", role: .cancel) { accountPendingRemoval = nil }
        } message: {
            if let account = accountPendingRemoval {
                Text("将从本机移除「\(store.accountRegistry.accountIdentityLabel(account)) · \(account.displayService)」及对应重置历史。若只想暂停采集并隐藏，可选「改为关闭此账号」。")
            }
        }
        .confirmationDialog(
            "断开此数据来源？",
            isPresented: Binding(get: { sourcePendingDisconnect != nil }, set: { if !$0 { sourcePendingDisconnect = nil } }),
            titleVisibility: .visible
        ) {
            if let source = sourcePendingDisconnect {
                Button("断开来源并移除子账号", role: .destructive) {
                    sourcePendingDisconnect = nil
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    store.accountRegistry.disconnectSnapshotSource(source.id)
                }
            }
            Button("取消", role: .cancel) { sourcePendingDisconnect = nil }
        } message: {
            if let source = sourcePendingDisconnect {
                Text("将移除来自「\(source.connection.name)」的全部已接入账号及保存的访问凭据。")
            }
        }
    }

    private var analysisIsOpen: Bool {
        if case .windowAnalysis = destination { return true }
        return false
    }

    private func openWindowAnalysis(_ target: WindowAnalysisTarget) {
        accountScroll.remember()
        focusedWindow = nil
        destination = .windowAnalysis(target)
    }

    private func returnFromDestination() {
        let previous = destination
        destination = nil
        if case .windowAnalysis = previous { accountScroll.restore() }
        guard case let .windowAnalysis(target) = previous,
              store.visibleDashboardAccounts.contains(where: { $0.id == target.accountID && $0.enabled }),
              let reading = store.readings[target.accountID],
              let window = reading.windows.first(where: { $0.id == target.window.id }),
              QuotaAnalysisRow.semantics(for: window, in: reading) == target.window else { return }
        focusedWindow = target
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            header.background(PanelStyle.surface)
            Divider()
            if selectedTab == .accounts {
                DashboardAccountToolbar(store: store, generation: generation, accountSearch: $accountSearch)
                    .background(PanelStyle.surface)
                accountList
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        notices
                        if selectedTab == .calendar {
                            ResetCalendarView(store: store, selectedDate: $calendarDate)
                        } else {
                            QuotaAnalysisView(store: store).id(store.isDemo)
                        }
                    }
                    .padding(16)
                }
                .id(selectedTab)
            }
            Divider()
            footer.background(PanelStyle.surface)
        }
    }

    @ViewBuilder private var notices: some View {
        if store.isDemo { demoBanner }
        errorNotice
    }

    @ViewBuilder private var errorNotice: some View {
        if !store.issues.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(store.issues.prefix(3))) { issue in
                    Label(issue.text, systemImage: "exclamationmark.circle")
                }
                if store.issues.count > 3 { Text("还有 \(store.issues.count - 3) 项") }
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var accountList: some View {
        let query = (accountSearch ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let list = store.dashboardAccountList(matching: query)
        let menuMetrics = expandedAccounts.isEmpty ? [:] : Dictionary(grouping: store.menuBarPresenter.availableMenuMetrics, by: \.accountID)
        let pinnedIDs = expandedAccounts.isEmpty ? [] : store.menuBarPresenter.effectiveMenuSelection
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if list.hasEnabledAccounts {
                    HStack(spacing: 8) {
                        Picker("账号筛选", selection: Binding(get: { store.insightPreferences.filter }, set: { filter in
                            // AppKit can deliver a segmented action inside an active
                            // SwiftUI update. Apply it in the next main-actor turn.
                            let wasDemo = store.isDemo
                            Task { @MainActor in
                                guard store.profileGeneration == generation, store.isDemo == wasDemo, !store.isStopped else { return }
                                var value = store.insightPreferences
                                guard value.filter != filter else { return }
                                value.filter = filter
                                store.storeInsights.updateInsightPreferences(value)
                            }
                        })) {
                            ForEach(QuotaAccountFilter.allCases, id: \.self) { filter in
                                Text("\(filter.title) \(list.count(for: filter))").tag(filter)
                            }
                        }
                        .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                        CodingOnlyPillToggle(isOn: Binding(get: { store.insightPreferences.codingOnly }, set: { codingOnly in
                            var value = store.insightPreferences
                            value.codingOnly = codingOnly
                            store.storeInsights.updateInsightPreferences(value)
                        }))
                        Spacer(minLength: 0)
                        Menu {
                            if list.groups.count > 1 {
                                Button("展开全部服务商") { collapsedProviders.removeAll() }
                                Button("收起全部服务商") { collapsedProviders = Set(list.groups.map(\.id)) }
                                Divider()
                            }
                            ForEach(list.groups) { group in
                                Button("\(group.title) · \(group.accounts.count)") {
                                    collapsedProviders.remove(group.id)
                                    proxy.scrollTo(group.id, anchor: .top)
                                }
                            }
                        } label: {
                            Text("服务商").font(.caption)
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .disabled(list.groups.isEmpty)
                        .help("跳至服务商").accessibilityLabel("跳至服务商")
                    }
                    .padding(.horizontal, 14).padding(.top, 3).padding(.bottom, 10)
                    .background(PanelStyle.surface)
                    Divider()
                }
                ScrollView {
                    // Eager layout gives each service a stable scroll target, including
                    // when individual account cards wrap or expand.
                    VStack(alignment: .leading, spacing: 12) {
                        notices
                        if !list.hasEnabledAccounts {
                            emptyState
                        } else if list.groups.isEmpty, !query.isEmpty {
                            VStack(spacing: 10) {
                                Text("当前筛选中没有匹配的账号").foregroundStyle(.secondary)
                                Button("清除搜索") { accountSearch = "" }
                            }
                            .frame(maxWidth: .infinity, minHeight: 130)
                        } else if list.groups.isEmpty {
                            VStack(spacing: 10) {
                                Text(emptyFilteredMessage).foregroundStyle(.secondary)
                                Button("查看全部账号") {
                                    var value = store.insightPreferences
                                    value.filter = .all
                                    value.codingOnly = false
                                    store.storeInsights.updateInsightPreferences(value)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 130)
                        } else {
                            ForEach(list.groups) { group in
                                let collapsed = collapsedProviders.contains(group.id)
                                VStack(alignment: .leading, spacing: 5) {
                                    ProviderHeading(group: group, collapsed: collapsed) {
                                        if collapsed { collapsedProviders.remove(group.id) }
                                        else { collapsedProviders.insert(group.id) }
                                    }
                                    if !collapsed {
                                        DashboardCardLayout {
                                            ForEach(group.accounts) { account in
                                                DashboardAccountCard(store: store, account: account,
                                                    menuMetrics: menuMetrics[account.id] ?? [], pinnedIDs: pinnedIDs,
                                                    expandedAccounts: $expandedAccounts, focusedWindow: $focusedWindow,
                                                    accountPendingRemoval: $accountPendingRemoval, openWindowAnalysis: openWindowAnalysis)
                                            }
                                        }
                                    }
                                }
                                .id(group.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(DashboardScrollPosition.Anchor(position: accountScroll))
                }
                .id(AccountListScope(filter: store.insightPreferences.filter, codingOnly: store.insightPreferences.codingOnly, query: query))
            }
        }
        .onChange(of: query) { _, _ in collapsedProviders.removeAll() }
        .onChange(of: store.insightPreferences.filter) { _, _ in collapsedProviders.removeAll() }
        .onChange(of: list.hasEnabledAccounts) { _, enabled in
            if !enabled { accountSearch = nil }
        }
    }

    private struct AccountListScope: Hashable {
        let filter: QuotaAccountFilter
        let codingOnly: Bool
        let query: String
    }

    private var header: some View {
        HStack(spacing: 6) {
            // The app icon uses three mint quota tracks on a dark tile.
            VStack(alignment: .leading, spacing: 2.5) {
                ForEach([13.0, 9.0, 11.0], id: \.self) { width in
                    Capsule().fill(.white.opacity(0.12))
                        .frame(width: 19, height: 3)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color(red: 0.40, green: 0.91, blue: 0.79)).frame(width: width)
                        }
                }
            }
            .frame(width: 27, height: 27)
            .background(Color(red: 0.08, green: 0.16, blue: 0.18).gradient, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            Text("TokenBar").font(.system(size: 16, weight: .bold, design: .rounded))
                .fixedSize()
            Spacer(minLength: 0)
            DashboardNavigation(section: $selectedTab)
            Spacer(minLength: 0)
            if !fillsWindow, selectedTab != .accounts, let openWindow = panel?.onOpenStandaloneWindow {
                Button {
                    openWindow(selectedTab)
                } label: {
                    Image(systemName: "macwindow.badge.plus").frame(width: 24, height: 24)
                }
                .help("在独立窗口打开，方便跨应用对照")
                .accessibilityLabel("在独立窗口打开")
            }
            if !fillsWindow, let panel {
                Button {
                    panel.isPinned.toggle()
                } label: {
                    Image(systemName: panel.isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(panel.isPinned ? PanelStyle.tint : .secondary)
                        .frame(width: 22, height: 24)
                }
                .help(panel.isPinned ? "取消固定面板（点击外部自动收起）" : "固定面板（切换其他应用时不自动收起）")
                .accessibilityLabel(panel.isPinned ? "取消固定面板" : "固定面板")
            }
            Button {
                Task {
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    await store.refreshScheduler.refresh()
                }
            } label: {
                if store.isRefreshing {
                    ProgressView().controlSize(.small).frame(width: 26, height: 24)
                } else {
                    Image(systemName: "arrow.clockwise").frame(width: 26, height: 24)
                }
            }
            .disabled(store.isRefreshing || !store.accountRegistry.hasRefreshableConnections)
            .help("刷新全部账号").accessibilityLabel("刷新全部账号")
            .keyboardShortcut("r")
            Button { showingConnection = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 25, height: 25)
                    .foregroundStyle(PanelStyle.tint)
                    .background(PanelStyle.tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
            }
            .disabled(store.isDemo || store.accountsReadFailed)
            .help(store.isDemo ? "退出演示后可添加账号" : "添加账号").accessibilityLabel("添加账号")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func destinationView(_ page: DashboardDestination) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: returnFromDestination) {
                    Label(analysisIsOpen ? "返回账号" : "返回", systemImage: "chevron.backward")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("[", modifiers: .command)
                Spacer()
            }
            .overlay { Text(page.title).font(.headline) }
            .padding(.horizontal, 16).frame(height: 46)
            .background(PanelStyle.surface)
            Divider()
            errorNotice
            ScrollView {
                switch page {
                case .settings:
                    DashboardSettingsView(store: store, cloud: cloud, onDisconnect: { sourcePendingDisconnect = $0 }, onOpenMCPSettings: {
                        destination = .mcpSettings
                    })
                        .frame(maxWidth: 540).padding(14)
                case .mcpSettings:
                    TokenBarMCPSettingsView(store: store)
                        .frame(maxWidth: 540).padding(14)
                case .reminders:
                    QuotaInsightsView(store: store).frame(maxWidth: 540).padding(14)
                case let .windowAnalysis(target):
                    QuotaAnalysisView(store: store, initialSelection: target.selection).padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PanelStyle.background)
        .tint(PanelStyle.tint)
    }

    @ViewBuilder private var emptyState: some View {
        if store.accountsReadFailed {
            ContentUnavailableView("账号配置未能读取", systemImage: "exclamationmark.folder",
                                   description: Text("原文件已保留，修复后请重新打开 TokenBar。"))
        } else if !store.accounts.isEmpty {
            ContentUnavailableView {
                Label("全部账号已关闭", systemImage: "pause.circle")
            } description: {
                Text("账号和历史仍保留，重新启用后恢复采集。")
            } actions: {
                Button("管理已关闭账号") { destination = .settings }
            }
        } else if store.isDemo {
            ContentUnavailableView("演示账号已移除", systemImage: "play.rectangle",
                                   description: Text("退出演示可返回自己的账号。"))
        } else if !store.snapshotSources.isEmpty || store.snapshotSourcesReadFailed {
            ContentUnavailableView {
                Label("暂无可显示的账号", systemImage: "tray")
            } description: {
                Text("可在设置中检查数据来源和自动加入选项。")
            } actions: {
                Button("管理数据来源") { destination = .settings }
            }
        } else {
            onboarding
        }
    }

    private var onboarding: some View {
        VStack(spacing: 15) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
                .padding(.top, 68)
            VStack(spacing: 7) {
                Text("把你的 Agent 额度放进菜单栏").font(.headline)
                Text("Codex、Claude Code、Grok Build\n以及支持 JSON 的其他服务")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineSpacing(3)
            }
            Button("添加第一个账号") { showingConnection = true }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .padding(.top, 3)
            Button("先看看演示") { store.loadDemo() }
                .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                .disabled(!store.canEnterDemo)
            Text("账号由你选择接入，凭据保留在本机。")
                .font(.caption2).foregroundStyle(.tertiary).padding(.top, 18)
        }
        .frame(maxWidth: .infinity)
    }

    private var demoBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "play.rectangle")
            Text("演示数据").fontWeight(.medium)
            Spacer()
            Button("退出演示") { store.exitDemo() }.buttonStyle(.plain)
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var footer: some View {
        let unread = store.storeInsights.unreadInsightCount
        return HStack(spacing: 10) {
            if !store.isDemo {
                Image(systemName: store.isRefreshing ? "arrow.triangle.2.circlepath" : "clock").font(.caption).foregroundStyle(.secondary)
                Text(store.isRefreshing ? "正在读取额度…" : lastRefreshText)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                destination = .reminders
                store.storeInsights.markInsightsRead()
            } label: {
                Label(unread > 0 ? "提醒 \(unread)" : "提醒", systemImage: unread > 0 ? "bell.badge" : "bell")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("提醒记录与设置")
            Button { destination = .settings } label: {
                Label("设置", systemImage: "gearshape").font(.caption)
            }
            .buttonStyle(.borderless).help("设置").accessibilityLabel("设置")
            .keyboardShortcut(",")
            Menu {
                if !fillsWindow, let openWindow = panel?.onOpenStandaloneWindow {
                    Button("在独立窗口打开") { openWindow(selectedTab) }
                    Divider()
                }
                Button("关于 TokenBar") { NSApp.orderFrontStandardAboutPanel(nil) }
                Divider()
                Button("退出 TokenBar") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("更多").accessibilityLabel("更多")
        }
        .padding(.horizontal, 16).frame(height: 38)
    }

    private var lastRefreshText: String {
        if !store.accountRegistry.hasRefreshableConnections {
            if store.accountsReadFailed { return "账号配置未能读取" }
            return store.accounts.isEmpty ? "暂无可刷新账号" : "已暂停采集"
        }
        guard let date = store.lastRefresh else { return "等待首次刷新" }
        return "上次检查 " + date.formatted(date: .omitted, time: .standard)
    }

    private var emptyFilteredMessage: String {
        switch store.insightPreferences.filter {
        case .favorites: return "还没有关注账号。"
        case .attention: return "当前没有需要处理的账号。"
        case .all: return store.insightPreferences.codingOnly ? "当前没有 Coding 账号。" : "暂无账号。"
        }
    }


}
