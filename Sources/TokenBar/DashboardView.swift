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

private struct WindowAnalysisTarget: Hashable {
    let accountID: UUID
    let window: QuotaWindowSemantics

    var selection: QuotaAnalysisSelection {
        QuotaAnalysisSelection(accountID: accountID.uuidString, windowKey: window.selectionKey)
    }
}

private enum DashboardDestination {
    case settings, reminders
    case windowAnalysis(WindowAnalysisTarget)

    var title: String {
        switch self {
        case .settings: return "设置"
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
        ProfileDashboardView.accountPresentation(for: account, product: product)
    }

    var body: some View {
        ProfileDashboardView(store: store, cloud: cloud, panel: panel, initialSection: initialSection,
                             fillsWindow: fillsWindow, onPanelSizeChange: onPanelSizeChange)
            // The store survives sign-in and logout; its drafts must not.
            .id(store.profileGeneration)
    }
}

private struct ProfileDashboardView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dashboardCountdownsPaused) private var countdownsPaused
    var cloud: GodWorkspace?
    var panel: DashboardPanelState?
    var fillsWindow: Bool
    var onPanelSizeChange: (CGSize) -> Void
    private let generation: Int
    @State private var showingConnection = false
    @State private var destination: DashboardDestination?
    @FocusState private var focusedWindow: WindowAnalysisTarget?
    @State private var expandedAccounts: Set<UUID> = []
    @State private var selectedTab: DashboardSection
    @State private var calendarDate = Date()
    @State private var showingPresetName = false
    @State private var presetName = ""
    @State private var editingPresetID: UUID?
    @State private var deletingPresetID: UUID?
    @State private var showingPresetDeletion = false
    @State private var accountPendingRemoval: AccountConfig?
    @State private var sourcePendingDisconnect: SnapshotSource?
    @State private var thresholdDraftText = ""
    @State private var thresholdDraftError: String?
    @State private var diagnosticsCopied = false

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
        self._thresholdDraftText = State(initialValue: store.insightPreferences.thresholds.map(String.init).joined(separator: ", "))
        self.onPanelSizeChange = onPanelSizeChange
    }

    var body: some View {
        let available = panel?.availableScreenSize ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let baseSize = selectedTab.panelSize(available: available)
        let presentedSize: CGSize = switch destination {
        case .windowAnalysis: DashboardSection.analysis.panelSize(available: available)
        case .settings, .reminders: DashboardSection.accounts.panelSize(available: available)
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
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: presentedSize, initial: true) { _, size in
            if !fillsWindow { onPanelSizeChange(size) }
        }
        .onChange(of: selectedTab) { _, section in panel?.section = section }
        .onChange(of: store.isDemo) { _, _ in destination = nil }
        .onChange(of: expandedAccounts) { _, _ in panel?.expandedAccounts = expandedAccounts }
        .sheet(isPresented: $showingConnection) {
            ConnectView(store: store)
        }
        .alert(editingPresetID == nil ? "新建组合" : "重命名组合", isPresented: $showingPresetName) {
            TextField("组合名称（最多 80 字）", text: $presetName)
            Button("取消", role: .cancel) { }
            Button("保存") {
                guard store.profileGeneration == generation, !store.isStopped else { return }
                let trimmed = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isValidPresetName(trimmed, editingID: editingPresetID) else { return }
                if let id = editingPresetID { store.menuPresetsController.rename(id: id, name: trimmed) }
                else { store.menuPresetsController.create(name: trimmed) }
            }
            .disabled(!isValidPresetName(presetName.trimmingCharacters(in: .whitespacesAndNewlines), editingID: editingPresetID))
        }
        .confirmationDialog("删除组合？", isPresented: $showingPresetDeletion, titleVisibility: .visible) {
            Button("删除组合", role: .destructive) {
                guard store.profileGeneration == generation, !store.isStopped,
                      let id = deletingPresetID else { return }
                store.menuPresetsController.delete(id: id)
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("当前菜单栏选择会保留。")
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

    private func isValidPresetName(_ trimmed: String, editingID: UUID?) -> Bool {
        guard !trimmed.isEmpty, trimmed.count <= 80,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        return !store.menuPresets.contains { $0.id != editingID && $0.name == trimmed }
    }

    private var analysisIsOpen: Bool {
        if case .windowAnalysis = destination { return true }
        return false
    }

    private func openWindowAnalysis(_ target: WindowAnalysisTarget) {
        focusedWindow = nil
        destination = .windowAnalysis(target)
    }

    private func returnFromDestination() {
        let previous = destination
        destination = nil
        guard case let .windowAnalysis(target) = previous,
              store.visibleDashboardAccounts.contains(where: { $0.id == target.accountID && $0.enabled }),
              let reading = store.readings[target.accountID],
              let window = reading.windows.first(where: { $0.id == target.window.id }),
              QuotaAnalysisRow.semantics(for: window, in: reading) == target.window else { return }
        focusedWindow = target
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if selectedTab == .accounts {
                presetSwitcher
                Divider()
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
            footer
        }
    }

    private var presetSwitcher: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(store.menuPresets) { preset in
                    Button {
                        guard store.profileGeneration == generation, !store.isStopped else { return }
                        store.menuPresetsController.select(id: preset.id)
                    } label: {
                        if store.activeMenuPresetID == preset.id {
                            Label(preset.name, systemImage: "checkmark")
                        } else { Text(preset.name) }
                    }
                }
                if !store.menuPresets.isEmpty { Divider() }
                Menu("管理组合…") {
                    Button("新建组合") {
                        editingPresetID = nil
                        presetName = ""
                        showingPresetName = true
                    }
                    if store.menuPresetsController.isModified, let active = store.menuPresetsController.active {
                        Button("放弃未保存修改") {
                            guard store.profileGeneration == generation, !store.isStopped else { return }
                            store.menuPresetsController.select(id: active.id)
                        }
                    }
                    if let active = store.menuPresetsController.active {
                        Divider()
                        Button("重命名「\(active.name)」") {
                            editingPresetID = active.id
                            presetName = active.name
                            showingPresetName = true
                        }
                        Button("删除「\(active.name)」", role: .destructive) {
                            deletingPresetID = active.id
                            showingPresetDeletion = true
                        }
                    }
                    let others = store.menuPresets.filter { $0.id != store.activeMenuPresetID }
                    if !others.isEmpty {
                        Divider()
                        ForEach(others) { preset in
                            Menu(preset.name) {
                                Button("重命名…") {
                                    editingPresetID = preset.id
                                    presetName = preset.name
                                    showingPresetName = true
                                }
                                Button("删除…", role: .destructive) {
                                    deletingPresetID = preset.id
                                    showingPresetDeletion = true
                                }
                            }
                        }
                    }
                }
            } label: {
                Text((store.menuPresetsController.active?.name ?? "组合") + (store.menuPresetsController.isModified ? " • 已修改" : ""))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("菜单栏组合")
            .accessibilityValue((store.menuPresetsController.active?.name ?? "未选择") + (store.menuPresetsController.isModified ? "，已修改" : ""))
            Spacer(minLength: 0)
            if store.menuPresetsController.isModified, let active = store.menuPresetsController.active {
                Button("保存到\(active.name)") {
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    store.menuPresetsController.saveActive()
                }
                .lineLimit(1)
            }
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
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
        let list = store.dashboardAccountList
        let menuMetrics = expandedAccounts.isEmpty ? [:] : Dictionary(grouping: store.menuBarPresenter.availableMenuMetrics, by: \.accountID)
        let pinnedIDs = expandedAccounts.isEmpty ? [] : store.menuBarPresenter.effectiveMenuSelection
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !store.accountRegistry.enabledAccounts.isEmpty {
                    HStack(spacing: 8) {
                        Picker("账号筛选", selection: Binding(get: { store.insightPreferences.filter }, set: { filter in
                            // AppKit can deliver a segmented action inside an active
                            // SwiftUI update. Apply it in the next main-actor turn.
                            Task { @MainActor in
                                guard store.profileGeneration == generation, !store.isStopped else { return }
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
                        Menu {
                            ForEach(list.groups) { group in
                                Button("\(group.title) · \(group.accounts.count)") {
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
                    .padding(.horizontal, 16).padding(.vertical, 7)
                    Divider()
                }
                ScrollView {
                    // Eager layout gives each service a stable scroll target, including
                    // when individual account cards wrap or expand.
                    VStack(alignment: .leading, spacing: 12) {
                        notices
                        if store.accountRegistry.enabledAccounts.isEmpty {
                            emptyState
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
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 7) {
                                        Text(group.title).font(.subheadline.weight(.semibold))
                                        Text(group.accounts.count.formatted()).font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Rectangle().fill(.separator).frame(height: 0.5)
                                    }
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("\(group.title)，\(group.accounts.count) 个账号")
                                    .accessibilityAddTraits(.isHeader)
                                    ForEach(group.accounts) { account in
                                        accountCard(account, menuMetrics: menuMetrics[account.id] ?? [], pinnedIDs: pinnedIDs)
                                    }
                                }
                                .id(group.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                }
                .id(AccountListScope(filter: store.insightPreferences.filter, codingOnly: store.insightPreferences.codingOnly))
            }
        }
    }

    private struct AccountListScope: Hashable {
        let filter: QuotaAccountFilter
        let codingOnly: Bool
    }

    private var header: some View {
        HStack(spacing: 9) {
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
            .frame(width: 30, height: 30)
            .background(Color(red: 0.08, green: 0.16, blue: 0.18).gradient, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            Text("TokenBar").font(.system(size: 17, weight: .semibold, design: .rounded))
                .fixedSize()
            Spacer(minLength: 0)
            Picker("查看内容", selection: $selectedTab) {
                Text("账号额度").tag(DashboardSection.accounts)
                Text("重置日历").tag(DashboardSection.calendar)
                Text("用量分析").tag(DashboardSection.analysis)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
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
                        .foregroundStyle(panel.isPinned ? Color.accentColor : .secondary)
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
            .disabled(store.isRefreshing || (store.accounts.isEmpty && store.snapshotSources.isEmpty))
            .help("刷新全部账号").accessibilityLabel("刷新全部账号")
            .keyboardShortcut("r")
            Button { showingConnection = true } label: {
                Image(systemName: "plus").frame(width: 26, height: 24)
            }
            .help("添加账号").accessibilityLabel("添加账号")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 10)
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
                Text(page.title).font(.headline)
            }
            .padding(.horizontal, 16).frame(height: 48)
            Divider()
            errorNotice
            ScrollView {
                switch page {
                case .settings:
                    settings.frame(maxWidth: 520).padding(16)
                case .reminders:
                    QuotaInsightsView(store: store).frame(maxWidth: 520).padding(16)
                case let .windowAnalysis(target):
                    QuotaAnalysisView(store: store, initialSelection: target.selection).padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var emptyState: some View {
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

    private func accountCard(_ account: AccountConfig, menuMetrics: [MenuQuotaMetric], pinnedIDs: Set<String>) -> some View {
        let reading = store.readings[account.id]
        let fresh = reading?.freshnessLevel(at: store.now) == .fresh
        let expanded = expandedAccounts.contains(account.id)
        let presentation = accountPresentation(account)
        let identity = store.accountRegistry.accountIdentityLabel(account)
        let identityHelp = store.accountRegistry.accountIdentityHelp(account)
        let service = serviceSummary(account, reading: reading)
        let status = reading?.displayStatus(at: store.now)
        let usageStage = fresh ? reading?.codexUsageStage : nil
        let statusTitle = usageStage?.title ?? status?.title ?? "等待首次读取"
        let statusColor: Color = if usageStage == .points || usageStage == .exhausted || usageStage == .reserve || status == .needsAuth {
            .orange
        } else if fresh && usageStage != .unconfirmed {
            .green
        } else {
            .secondary
        }
        let isFavorite = store.insightPreferences.favorites.contains(account.id)
        let disclosureHint = expanded ? "收起账号详情" : "展开账号详情"
        return VStack(alignment: .leading, spacing: expanded ? 12 : 9) {
            HStack(spacing: 5) {
                Button {
                    if expanded { expandedAccounts.remove(account.id) }
                    else { expandedAccounts.insert(account.id) }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: presentation.symbol)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(presentation.color)
                            .frame(width: 32, height: 32)
                            .background(presentation.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(identity)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(2).truncationMode(.middle)
                                .fixedSize(horizontal: false, vertical: true)
                                .help(identityHelp)
                            HStack(spacing: 5) {
                                Text(service).lineLimit(1).help(service)
                                Circle()
                                    .fill(statusColor)
                                    .frame(width: 4, height: 4)
                                Text(statusTitle).fixedSize()
                                if fresh, let reading, let alert = accountAlert(reading) {
                                    alertLabel(alert)
                                }
                            }
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(identity)，\(service)，\(statusTitle)")
                .accessibilityValue(expanded ? "已展开" : "已折叠")
                .accessibilityHint(identityHelp == identity ? disclosureHint : identityHelp + "\n" + disclosureHint)
                Button { store.storeInsights.toggleFavorite(account) } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isFavorite ? Color.orange : .secondary)
                        .frame(width: 26, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isFavorite ? "取消关注" : "关注账号")
                .accessibilityLabel("\(isFavorite ? "取消关注" : "关注") \(identity)")
            }

            if let reading {
                if expanded {
                    if reading.visibleWindows.isEmpty && !reading.hasVisibleSupplementalQuota && !reading.hasUsageMetrics {
                        Text(fresh ? "暂无可显示额度" : "—")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else if !reading.visibleWindows.isEmpty {
                        VStack(spacing: 12) {
                            ForEach(reading.visibleWindows) { window in
                                let metric = menuMetrics.first { $0.kind != .credits && $0.windowID == window.id }
                                quotaRow(window, account: account, reading: reading, fresh: fresh, menuMetric: metric, pinnedIDs: pinnedIDs)
                            }
                        }
                    }
                    if reading.hasUsageMetrics { UsageMetricsView(reading: reading, now: store.now, expanded: true) }
                    if reading.credits != nil || reading.unlimitedCredits {
                        HStack {
                            smallMetric("点数", value: reading.unlimitedCredits ? "不限量" : formatted(reading.credits), reading: reading)
                            Spacer()
                            if let metric = menuMetrics.first(where: { $0.kind == .credits }) {
                                menuPinButton(metric, pinned: pinnedIDs.contains(metric.id))
                            }
                        }
                    }
                    if let count = ResetCardAvailability(reading: reading, at: store.now).availableCount {
                        smallMetric("重置卡", value: "\(count) 张", reading: reading)
                    }
                } else {
                    compactSummary(account: account, reading: reading, fresh: fresh)
                    if let forecast = store.dashboardForecastCache.forecast(accountID: account.id, reading: reading, now: store.now) {
                        Text(forecast.text)
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .lineLimit(1).help(forecast.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(forecast.accessibilityLabel)
                    }
                    ForEach(ClaudeResetDeadline.rows(account: account, reading: reading)) { deadline in
                        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
                        HStack(alignment: .firstTextBaseline) {
                            Text(deadline.label).foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Text(deadline.date.map { presentation.value($0.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(Locale(identifier: "zh_CN")))) } ?? "未提供")
                                .monospacedDigit().foregroundStyle(fresh ? .primary : .secondary)
                        }
                        .font(.system(size: 10))
                        .accessibilityElement(children: .combine)
                        .help([deadline.label + "：" + (deadline.date.map { $0.formatted(date: .complete, time: .shortened) } ?? "未提供"), presentation.observation()].compactMap { $0 }.joined(separator: "；"))
                    }
                }
                if !fresh, !reading.detail.isEmpty, expanded || reading.hasVisibleQuota {
                    Text(reading.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(expanded ? nil : 1).help(reading.detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let observation = AccountReadingPresentation(reading: reading, at: store.now).observation() {
                    Text(observation)
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                }
                if expanded { accountDetails(account, reading: reading, fresh: fresh) }
            } else if expanded {
                sourceDetails(account)
                officialUsageLink(account, reading: nil)
                removeButton(account)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(expanded ? Color.accentColor.opacity(0.48) : Color(nsColor: .separatorColor), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }

    private func compactSummary(account: AccountConfig, reading: AccountReading, fresh: Bool) -> some View {
        let windows = reading.visibleWindows
        let count = ResetCardAvailability(reading: reading, at: store.now).availableCount
        let hasCredits = reading.credits != nil || reading.unlimitedCredits
        let report = ReportedResetCards.forDisplay(reading: reading)
        return VStack(alignment: .leading, spacing: 8) {
            // A fixed pair of flexible columns keeps each track beside its
            // own window and gives long labels a bounded width to wrap into.
            ForEach(Array(stride(from: 0, to: windows.count, by: 2)), id: \.self) { index in
                HStack(alignment: .top, spacing: 16) {
                    compactWindow(windows[index], account: account, reading: reading, fresh: fresh)
                    if index + 1 < windows.count {
                        compactWindow(windows[index + 1], account: account, reading: reading, fresh: fresh)
                    } else if windows.count > 1 {
                        Color.clear.frame(height: 0).frame(maxWidth: .infinity)
                            .accessibilityHidden(true)
                    }
                }
            }
            if hasCredits || count != nil {
                MetricFlowLayout(horizontalSpacing: 16, verticalSpacing: 5) {
                    if hasCredits {
                        compactSupplement("点数", value: reading.unlimitedCredits ? "不限量" : formatted(reading.credits), reading: reading)
                    }
                    if let count {
                        compactSupplement("重置卡", value: "\(count) 张", reading: reading)
                    }
                }
            }
            if windows.isEmpty, !hasCredits, count == nil {
                if reading.hasUsageMetrics {
                    UsageMetricsView(reading: reading, now: store.now)
                } else if report == nil {
                    let notice = fresh ? "暂无可显示额度" : (reading.detail.isEmpty ? reading.displayStatus(at: store.now).title : reading.detail)
                    Text(notice).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(2).help(notice).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let report { reportedResetCardSummary(report) }
        }
    }

    @ViewBuilder
    private func compactWindow(_ window: QuotaWindow, account: AccountConfig, reading: AccountReading, fresh: Bool) -> some View {
        let target = analysisTarget(for: window, account: account, reading: reading)
        let name = shortWindowTitle(window)
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        let title = HStack(spacing: 4) {
            Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
            if target != nil {
                Image(systemName: "chart.xyaxis.line").font(.system(size: 10)).foregroundStyle(.tint)
            }
        }
        let value = Text(presentation.value(window.displayValue))
            .font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
            .foregroundStyle(fresh ? quotaColor(window.remainingPercent) : .secondary)
        let hasBalance = !window.unlimited && (window.remainingPercent != nil || window.remaining != nil)
        let pace = QuotaUsageAnalysis.cyclePace(window: window, reading: reading, now: store.now)
        let spoken = (hasBalance ? "剩余 " : "") + presentation.value(window.displayValue)
            + (pace.map { "，" + $0.markerDescription } ?? "")
        let fullTitle = window.title + (window.model.map { " · " + $0 } ?? "")
        let content = VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    title
                    Spacer(minLength: 0)
                    value
                }
                VStack(alignment: .leading, spacing: 1) {
                    title.lineLimit(2)
                    value
                }
            }
            if presentation.observedAt != nil, !window.unlimited, let percent = window.remainingPercent {
                QuotaPaceTrack(remainingPercent: percent, tint: fresh ? quotaColor(percent) : .secondary, pace: pace)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        let label = [fullTitle + "，" + spoken, presentation.observation()].compactMap { $0 }.joined(separator: "，")
        if let target {
            Button { openWindowAnalysis(target) } label: { content }
                .buttonStyle(.plain)
                .focused($focusedWindow, equals: target)
                .help(label + "，查看用量分析")
                .accessibilityLabel(label)
                .accessibilityHint("查看此窗口的用量分析")
        } else {
            content.help(label).accessibilityRepresentation { Text(label) }
        }
    }

    private func analysisTarget(for window: QuotaWindow, account: AccountConfig, reading: AccountReading) -> WindowAnalysisTarget? {
        guard account.enabled, let semantics = QuotaAnalysisRow.semantics(for: window, in: reading) else { return nil }
        return WindowAnalysisTarget(accountID: account.id, window: semantics)
    }

    private func compactSupplement(_ label: String, value: String, reading: AccountReading) -> some View {
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            Text(presentation.value(value)).fontWeight(.semibold).foregroundStyle(presentation.freshness == .fresh ? .primary : .secondary)
        }
        .font(.system(size: 11)).monospacedDigit()
        .accessibilityElement(children: .combine)
        .help(presentation.observation() ?? label)
    }

    private func shortWindowTitle(_ window: QuotaWindow) -> String {
        let label = window.label.replacingOccurrences(of: " ", with: "")
        switch window.group {
        case "reserve": return "Reserve" + (window.model.map { " " + $0 } ?? "") + " " + label
        case "code-review": return "审查 " + label
        case "additional": return "附加 " + label
        default: return label
        }
    }

    private func accountAlert(_ reading: AccountReading) -> String? {
        let alerts = reading.visibleWindows.compactMap {
            $0.alert(at: store.now, resetHours: store.noticePreferences.resetHours,
                     resetMinimumPercent: store.noticePreferences.resetMinimumPercent)
        }
        return alerts.contains("即将重置") ? "即将重置" : alerts.first
    }

    private func alertLabel(_ alert: String) -> some View {
        let tint = alert == "即将重置" ? Color.red : .orange
        return Text(alert).font(.system(size: 9, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(tint.opacity(0.1), in: Capsule())
            .fixedSize()
    }

    private func menuPinButton(_ metric: MenuQuotaMetric, pinned: Bool) -> some View {
        let action = pinned ? "从菜单栏移除" : "在菜单栏显示"
        return Button { store.menuBarPresenter.setMenuMetric(metric, enabled: !pinned) } label: {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(pinned ? Color.accentColor : .secondary)
                .frame(width: 25, height: 25)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(action + " · " + metric.windowLabel)
        .accessibilityLabel(action + " " + metric.accountName + " " + metric.windowLabel)
        .accessibilityValue(pinned ? "已显示" : "未显示")
    }

    private func quotaRow(_ window: QuotaWindow, account: AccountConfig, reading: AccountReading, fresh: Bool,
                          menuMetric: MenuQuotaMetric?, pinnedIDs: Set<String>) -> some View {
        let pace = QuotaUsageAnalysis.cyclePace(window: window, reading: reading, now: store.now)
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(window.title).font(.system(size: 12, weight: .medium))
                    if let model = window.model, !model.isEmpty {
                        Text(model).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if fresh, let alert = window.alert(at: store.now, resetHours: store.noticePreferences.resetHours,
                                                  resetMinimumPercent: store.noticePreferences.resetMinimumPercent) {
                    alertLabel(alert)
                }
                Text(presentation.value(window.displayValue))
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(fresh ? quotaColor(window.remainingPercent) : .secondary)
                    .accessibilityLabel(presentation.value(window.displayValue) + (pace.map { "，" + $0.markerDescription } ?? ""))
                    .help(presentation.observation() ?? window.title)
                if let target = analysisTarget(for: window, account: account, reading: reading) {
                    Button { openWindowAnalysis(target) } label: {
                        Image(systemName: "chart.xyaxis.line").frame(width: 25, height: 25)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.tint)
                    .focused($focusedWindow, equals: target)
                    .help("查看此窗口的用量分析")
                    .accessibilityLabel("分析 " + window.title + (window.model.map { " · " + $0 } ?? ""))
                }
                if let menuMetric, window.remainingPercent != nil {
                    menuPinButton(menuMetric, pinned: pinnedIDs.contains(menuMetric.id))
                }
            }
            if presentation.observedAt != nil, !window.unlimited, let percent = window.remainingPercent {
                QuotaPaceTrack(remainingPercent: percent, tint: fresh ? quotaColor(percent) : .secondary, pace: pace)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .help(pace?.markerDescription ?? [window.title + "，剩余 " + presentation.value(window.displayValue), presentation.observation()].compactMap { $0 }.joined(separator: "；"))
            }
            HStack {
                if let remaining = window.remaining, let limit = window.limit, window.unit != "percent" {
                    Text(presentation.value("\(formatted(remaining)) / \(formatted(limit)) \(window.unit)"))
                }
                Spacer(minLength: 4)
                if let reset = window.resetsAt {
                    if fresh {
                        if countdownsPaused {
                            Text(countdown(to: reset, now: .now)).monospacedDigit()
                                .help(reset.formatted(date: .complete, time: .complete))
                        } else {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(countdown(to: reset, now: context.date)).monospacedDigit()
                            }
                            .help(reset.formatted(date: .complete, time: .complete))
                        }
                    } else {
                        Text(presentation.value(reset.formatted(date: .abbreviated, time: .shortened)) + " 重置")
                            .monospacedDigit()
                            .help(presentation.observation() ?? window.title)
                    }
                }
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
            QuotaTrendView(window: window, reading: reading, now: store.now, expectedRange: store.trendRange)
        }
    }

    private func smallMetric(_ label: String, value: String, reading: AccountReading) -> some View {
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label).foregroundStyle(.secondary)
            Text(presentation.value(value)).fontWeight(.medium).monospacedDigit()
                .foregroundStyle(presentation.freshness == .fresh ? .primary : .secondary)
        }.font(.system(size: 11))
        .help(presentation.observation() ?? label)
    }

    private func accountDetails(_ account: AccountConfig, reading: AccountReading, fresh: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if let email = store.accountRegistry.accountEmail(account) {
                Label(email, systemImage: "envelope")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .help(store.accountRegistry.accountIdentityHelp(account))
                    .accessibilityLabel("邮箱，" + email)
            }
            sourceDetails(account)
            officialUsageLink(account, reading: reading)
            if fresh, !reading.detail.isEmpty {
                Text(reading.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            let cardAvailability = ResetCardAvailability(reading: reading, at: store.now)
            if !cardAvailability.visibleCards.isEmpty {
                resetCardItems(cardAvailability)
            }
            if let report = ReportedResetCards.forDisplay(reading: reading) {
                reportedResetCardSummary(report)
                if let observed = report.detailsAt {
                    Text("\(report.provenance == .officialWeb ? "核验" : "确认")于 \(observed.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                resetCardItems(report.availability(at: store.now))
            }
            HStack {
                Text("检查于 \(reading.checkedAt.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                Spacer()
                removeButton(account)
            }
        }
    }

    @ViewBuilder
    private func officialUsageLink(_ account: AccountConfig, reading: AccountReading?) -> some View {
        if let page = OfficialUsagePage.destination(for: account, reading: reading) {
            Link(destination: page.url) {
                Label("官方用量页", systemImage: "arrow.up.right.square")
            }
            .font(.caption)
            .accessibilityLabel(page.accessibilityLabel)
        }
    }

    private func reportedResetCardSummary(_ report: ReportedResetCards) -> some View {
        let count = report.availability(at: store.now).availableCount
        return Text("重置卡 \(count.map { "\($0) 张" } ?? "数量待确认") · \(report.sourceLabel(at: store.now))")
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func resetCardItems(_ availability: ResetCardAvailability) -> some View {
        ForEach(availability.visibleCards) { item in
            HStack(alignment: .top, spacing: 8) {
                Label("\(item.card.displayTitle) \(item.index + 1)", systemImage: "ticket")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(resetCardStatus(item.card.status))
                    if let expiry = item.card.expiresAt {
                        Text("\(expiry.formatted(date: .abbreviated, time: .shortened)) 到期")
                    } else {
                        Text("到期时间未提供")
                    }
                    if let granted = item.card.grantedAt {
                        Text("\(granted.formatted(date: .abbreviated, time: .shortened)) 领取")
                    } else if let starts = item.card.startsAt {
                        Text("\(starts.formatted(date: .abbreviated, time: .shortened)) 起可用")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }

    private func sourceDetails(_ account: AccountConfig) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("数据源 · " + sourceMethod(account.method))
                .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            Text(sourceLocation(account))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if account.method == .snapshotSSH, account.sshUseSudo == true {
                Text("使用已有 sudo 只读权限")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if !account.sourceAccountID.isEmpty {
                Text("账号 ID · " + account.sourceAccountID)
                    .font(.system(size: 10)).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func sourceMethod(_ method: ConnectionMethod) -> String {
        switch method {
        case .localFile: return "凭据文件"
        case .keychain: return "钥匙串"
        case .grokCLI: return "本机 CLI"
        case .snapshotFile: return "本地 JSON"
        case .snapshotURL: return "HTTPS JSON"
        case .snapshotSSH: return "SSH JSON"
        }
    }

    private func sourceLocation(_ account: AccountConfig) -> String {
        guard !account.location.isEmpty else { return "演示来源" }
        if account.method == .snapshotSSH {
            return (account.sshHost ?? "未设置主机") + ":" + account.location
        }
        guard account.method == .snapshotURL, var components = URLComponents(string: account.location) else { return account.location }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "HTTPS 数据源"
    }

    private func removeButton(_ account: AccountConfig) -> some View {
        HStack(spacing: 14) {
            Button("关闭此账号") { store.accountRegistry.setAccountEnabled(account, enabled: false) }
                .foregroundStyle(.secondary)
            Button("移除此账号", role: .destructive) { accountPendingRemoval = account }
                .foregroundStyle(.red.opacity(0.85))
        }
        .buttonStyle(.plain).font(.system(size: 10))
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let cloud, !store.isDemo { GodAccountView(cloud: cloud); Divider() }
            Toggle("登录时启动", isOn: Binding(get: { store.launchAtLogin }, set: { store.setLaunchAtLogin($0) }))
                .toggleStyle(.switch).controlSize(.small)
            HStack {
                Text("自动刷新")
                Spacer()
                Picker("自动刷新间隔", selection: Binding(get: { store.refreshSeconds }, set: { store.updateRefreshInterval($0) })) {
                    Text("10 秒").tag(10.0)
                    Text("15 秒").tag(15.0)
                    Text("30 秒").tag(30.0)
                    Text("60 秒").tag(60.0)
                    Text("120 秒").tag(120.0)
                }
                .labelsHidden().frame(width: 100)
            }
            menuNoticeSettings
            Divider()
            if !store.accountRegistry.disabledAccounts.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    Text("已关闭账号").font(.system(size: 12, weight: .semibold))
                    ForEach(store.accountRegistry.disabledAccounts) { account in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(store.accountRegistry.accountIdentityLabel(account))
                                    .lineLimit(2).truncationMode(.middle)
                                    .help(store.accountRegistry.accountIdentityHelp(account))
                                Text(account.displayService).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button("重新启用") { store.accountRegistry.setAccountEnabled(account, enabled: true) }
                                .buttonStyle(.link).font(.caption)
                                .accessibilityLabel("重新启用 " + store.accountRegistry.accountIdentityLabel(account))
                        }
                    }
                }
                Divider()
            }
            if !store.snapshotSources.isEmpty {
                ForEach(store.snapshotSources) { source in
                    VStack(alignment: .leading, spacing: 5) {
                        Toggle("自动加入新账号 · \(source.connection.name)", isOn: Binding(
                            get: { source.discoversAccounts },
                            set: { store.accountRegistry.setAccountDiscovery(source.id, enabled: $0) }
                        ))
                        .toggleStyle(.switch).controlSize(.small)
                        if !source.excludedAccountIDs.isEmpty {
                            Button("恢复已移除的 \(source.excludedAccountIDs.count) 个账号") {
                                store.accountRegistry.restoreExcludedAccounts(source.id)
                            }.buttonStyle(.link).font(.caption)
                        }
                        Button("断开此来源", role: .destructive) { sourcePendingDisconnect = source }
                            .buttonStyle(.link).font(.caption).foregroundStyle(.red)
                    }
                }
                Divider()
            }
            if Bundle.main.object(forInfoDictionaryKey: "TokenBarAppGroup") is String {
                VStack(alignment: .leading, spacing: 4) {
                    Text("桌面小组件").font(.subheadline.weight(.medium))
                    Text("桌面右键 → 编辑小组件 → TokenBar")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("优先显示菜单栏选中的账号，点按小组件打开详情。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Divider()
            }
            menuQuotaSettings
            Divider()
            HStack(spacing: 8) {
                Button("复制脱敏诊断") {
                    let report = Diagnostics.shared.report(persistence: store.persistence, polling: store.refreshScheduler.diagnosticsPollingState)
                    NSPasteboard.general.clearContents()
                    diagnosticsCopied = NSPasteboard.general.setString(report, forType: .string)
                }
                .buttonStyle(.link)
                if diagnosticsCopied { Text("已复制").foregroundStyle(.secondary) }
            }
            .font(.caption)
            .task(id: diagnosticsCopied) {
                guard diagnosticsCopied else { return }
                do {
                    try await Task.sleep(for: .seconds(2))
                    diagnosticsCopied = false
                } catch {}
            }
        }
        .font(.subheadline).padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private var menuNoticeSettings: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("菜单栏提醒", isOn: noticeBinding(\.enabled))
                .font(.system(size: 12, weight: .semibold))
            VStack(alignment: .leading, spacing: 8) {
                Toggle("临近重置且仍有余量", isOn: noticeBinding(\.useBeforeReset))
                HStack {
                    Text("重置前提醒").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Picker("重置前提醒", selection: noticeBinding(\.resetHours)) {
                        ForEach(NoticePreferences.resetHourOptions, id: \.self) { Text("\($0) 小时").tag($0) }
                    }
                    .labelsHidden().frame(width: 100)
                }
                .disabled(!store.noticePreferences.useBeforeReset)
                Stepper("剩余至少 \(store.noticePreferences.resetMinimumPercent)%", value: noticeBinding(\.resetMinimumPercent),
                        in: NoticePreferences.resetMinimumPercentRange, step: 10)
                    .font(.caption)
                    .disabled(!store.noticePreferences.useBeforeReset)
                Toggle("余量不足", isOn: noticeBinding(\.lowBalance))
                HStack(spacing: 8) {
                    Text("低余量阈值（%）").font(.caption).foregroundStyle(.secondary)
                    TextField("20, 10", text: $thresholdDraftText)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .frame(width: 108)
                        .onSubmit { applyThresholdDraft() }
                    if thresholdDraftText != store.insightPreferences.thresholds.map(String.init).joined(separator: ", ") {
                        Button("应用") { applyThresholdDraft() }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                if let thresholdDraftError {
                    Text(thresholdDraftError).font(.caption2).foregroundStyle(.red)
                }
                Toggle("进入新周期", isOn: noticeBinding(\.newCycle))
                Toggle("重置卡即将到期", isOn: noticeBinding(\.resetCardExpiry))
                HStack {
                    Text("重置卡提前提醒").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Picker("重置卡提前提醒", selection: Binding(
                        get: { store.insightPreferences.expiryHours },
                        set: { hours in
                            var prefs = store.insightPreferences
                            prefs.expiryHours = hours
                            store.storeInsights.updateInsightPreferences(prefs)
                        }
                    )) {
                        ForEach([6, 12, 24, 48], id: \.self) { Text("\($0) 小时").tag($0) }
                    }
                    .labelsHidden().frame(width: 100)
                }
                Toggle("账号需要登录", isOn: noticeBinding(\.needsLogin))
                HStack(spacing: 8) {
                    Picker("静默开始", selection: noticeBinding(\.quietStart)) {
                        ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
                    }
                    Picker("结束", selection: noticeBinding(\.quietEnd)) {
                        ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
                    }
                }
                HStack {
                    Text("静默与日历时区").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Picker("静默与日历时区", selection: Binding(
                        get: { store.calendarTimeZoneID },
                        set: { store.setCalendarTimeZone($0) }
                    )) {
                        ForEach(ResetTimeZoneCatalog.options) { option in
                            Text(option.title).tag(option.id)
                        }
                    }
                    .labelsHidden().frame(width: 120)
                }
                Text("开始与结束相同表示不静默。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!store.noticePreferences.enabled)
        }
        .toggleStyle(.switch).controlSize(.small)
        .onChange(of: store.insightPreferences.thresholds) { _, values in
            thresholdDraftText = values.map(String.init).joined(separator: ", ")
            thresholdDraftError = nil
        }
    }

    private func applyThresholdDraft() {
        guard store.profileGeneration == generation, !store.isStopped else { return }
        let parts = thresholdDraftText.components(separatedBy: CharacterSet(charactersIn: ",， ")).filter { !$0.isEmpty }
        let numbers = parts.compactMap(Int.init)
        guard !numbers.isEmpty, numbers.count == parts.count, numbers.count <= 5,
              numbers.allSatisfy({ (1...99).contains($0) }) else {
            thresholdDraftError = "阈值请填 1–99 的整数，最多 5 个。"
            return
        }
        var value = store.insightPreferences
        value.thresholds = numbers
        store.storeInsights.updateInsightPreferences(value)
        thresholdDraftError = nil
    }

    private func noticeBinding<Value>(_ keyPath: WritableKeyPath<NoticePreferences, Value>) -> Binding<Value> {
        Binding(get: { store.noticePreferences[keyPath: keyPath] }, set: { value in
            var preferences = store.noticePreferences
            preferences[keyPath: keyPath] = value
            store.storeInsights.updateNoticePreferences(preferences)
        })
    }

    private var menuQuotaSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("菜单栏显示").font(.system(size: 12, weight: .semibold))
                Spacer()
                if let active = store.menuPresetsController.active {
                    Text(active.name + (store.menuPresetsController.isModified ? " · 已修改" : ""))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    if store.menuPresetsController.isModified {
                        Button("保存") { store.menuPresetsController.saveActive() }
                            .buttonStyle(.link).font(.system(size: 10))
                    }
                }
                Text("已选 \(selectedMenuQuotaCount) 项")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Toggle("显示 Agent 图标", isOn: Binding(
                get: { store.showsAgentPrefix },
                set: { store.menuBarPresenter.setShowsAgentPrefix($0) }
            ))
            .toggleStyle(.switch).controlSize(.small)
            .help("关闭后仅显示数值。")
            if store.menuBarPresenter.availableMenuMetrics.isEmpty {
                Text("暂无可显示的额度")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(store.orderedAccounts.filter(\.enabled)) { account in
                    let metrics = store.menuBarPresenter.availableMenuMetrics.filter { $0.accountID == account.id }
                    if !metrics.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(store.accountRegistry.accountIdentityLabel(account))
                                    .font(.system(size: 14, weight: .semibold))
                                    .lineLimit(2).truncationMode(.middle)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .help(store.accountRegistry.accountIdentityHelp(account))
                                Text(account.displayService).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            ForEach(metrics) { metric in
                                Toggle(metric.windowLabel, isOn: Binding(
                                    get: { store.menuBarPresenter.menuMetricSelected(metric) },
                                    set: { store.menuBarPresenter.setMenuMetric(metric, enabled: $0) }
                                ))
                                .font(.system(size: 11)).toggleStyle(.switch).controlSize(.mini)
                                .accessibilityLabel("\(store.accountRegistry.accountIdentityLabel(account)) · \(account.displayService) · \(metric.windowLabel)，在菜单栏显示")
                            }
                        }
                    }
                }
            }
        }
    }

    private var selectedMenuQuotaCount: Int {
        store.menuBarPresenter.availableMenuMetrics.filter {
            store.menuBarPresenter.menuMetricSelected($0)
        }.count
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if !store.isDemo {
                Circle().fill(store.isRefreshing ? Color.orange : Color.secondary.opacity(0.5)).frame(width: 5, height: 5)
                Text(store.isRefreshing ? "正在读取额度…" : lastRefreshText)
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                destination = .reminders
                store.storeInsights.markInsightsRead()
            } label: {
                Label(store.storeInsights.unreadInsightCount > 0 ? "提醒 \(store.storeInsights.unreadInsightCount)" : "提醒", systemImage: store.storeInsights.unreadInsightCount > 0 ? "bell.badge" : "bell")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("提醒记录与设置")
            Button { destination = .settings } label: {
                Image(systemName: "gearshape").frame(width: 26, height: 26)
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
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var lastRefreshText: String {
        guard let date = store.lastRefresh else { return "等待首次刷新" }
        return "更新于 " + date.formatted(date: .omitted, time: .standard)
    }

    private func formatted(_ value: Double?) -> String {
        guard let value else { return "未提供" }
        return value.formatted(.number.precision(.fractionLength(0...2)))
    }

    private func countdown(to date: Date, now: Date) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded(.up))
        guard seconds > 0 else { return "等待重置后更新" }
        let days = seconds / 86400, hours = (seconds % 86400) / 3600
        let minutes = (seconds % 3600) / 60, remainder = seconds % 60
        if days > 0 { return String(format: "%d天 %02d:%02d:%02d 后重置", days, hours, minutes, remainder) }
        if hours > 0 { return String(format: "%d:%02d:%02d 后重置", hours, minutes, remainder) }
        return String(format: "%d:%02d 后重置", minutes, remainder)
    }

    private func resetCardStatus(_ status: String) -> String {
        switch status.lowercased() {
        case "available", "active", "unused": return "可用"
        case "used", "redeemed": return "已使用"
        case "expired": return "已过期"
        case "redeeming": return "使用中"
        default: return "待确认"
        }
    }

    private func quotaColor(_ percent: Double?) -> Color {
        guard let percent else { return .primary }
        return percent < 20 ? .red : percent < 50 ? .orange : .green
    }

    private var emptyFilteredMessage: String {
        switch store.insightPreferences.filter {
        case .favorites: return "还没有关注账号。"
        case .attention: return "当前没有需要处理的账号。"
        case .all: return store.insightPreferences.codingOnly ? "当前没有 Coding 账号。" : "暂无账号。"
        }
    }

    private func serviceSummary(_ account: AccountConfig, reading: AccountReading?) -> String {
        guard let plan = SubscriptionPlanLabel.displayName(planName: reading?.planName,
                                                          multiplier: reading?.planMultiplier,
                                                          isCodex: account.isCodexService) else {
            return account.displayService
        }
        return account.displayService + " · " + plan
    }

    private func accountPresentation(_ account: AccountConfig) -> (symbol: String, color: Color) {
        Self.accountPresentation(for: account, product: store.readings[account.id]?.product)
    }

    static func accountPresentation(for account: AccountConfig, product: String? = nil) -> (symbol: String, color: Color) {
        ProviderDisplayMetadata.presentation(kind: account.provider.rawValue, service: account.displayService,
            providerKey: AccountDisplayOrder.providerKey(
                product: product ?? (account.provider == .snapshot ? nil : account.provider.rawValue),
                provider: account.displayService, sourceID: account.orderingSourceID))
    }

}
