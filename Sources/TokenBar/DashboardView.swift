import SwiftUI
import AppKit
import TokenBarWidgetShared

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
    var onPanelSizeChange: (CGSize) -> Void
    @State private var showingConnection = false
    @State private var destination: DashboardDestination?
    @FocusState private var focusedWindow: WindowAnalysisTarget?
    @State private var expandedAccounts: Set<UUID> = []
    @State private var selectedTab: DashboardSection
    @State private var calendarDate = Date()

    init(store: AppStore, cloud: GodWorkspace? = nil, panel: DashboardPanelState? = nil,
         initialSection: DashboardSection = .accounts,
         onPanelSizeChange: @escaping (CGSize) -> Void = { _ in }) {
        self.store = store
        self.cloud = cloud
        self.panel = panel
        self._selectedTab = State(initialValue: panel?.section ?? initialSection)
        self._expandedAccounts = State(initialValue: panel?.expandedAccounts ?? [])
        self.onPanelSizeChange = onPanelSizeChange
    }

    var body: some View {
        let baseSize = selectedTab.panelSize()
        let presentedSize = analysisIsOpen ? DashboardSection.analysis.panelSize() : baseSize
        ZStack {
            dashboard
                // Keep the account list's scroll view and its original wrapping
                // width while a window analysis uses the larger panel.
                .frame(width: baseSize.width, height: baseSize.height)
                .disabled(destination != nil)
                .allowsHitTesting(destination == nil)
                .accessibilityHidden(destination != nil)
            if let destination {
                destinationView(destination)
            }
        }
        .frame(width: presentedSize.width, height: presentedSize.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: presentedSize, initial: true) { _, size in onPanelSizeChange(size) }
        .onChange(of: selectedTab) { _, section in panel?.section = section }
        .onChange(of: store.isDemo) { _, _ in destination = nil }
        .onChange(of: expandedAccounts) { _, _ in panel?.expandedAccounts = expandedAccounts }
        .sheet(isPresented: $showingConnection) {
            ConnectView(store: store)
        }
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

    @ViewBuilder private var notices: some View {
        if store.isDemo { demoBanner }
        errorNotice
    }

    @ViewBuilder private var errorNotice: some View {
        if let message = store.errorMessage, !message.isEmpty {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var accountList: some View {
        let list = store.dashboardAccountList
        let menuMetrics = expandedAccounts.isEmpty ? [:] : Dictionary(grouping: store.availableMenuMetrics, by: \.accountID)
        let pinnedIDs = expandedAccounts.isEmpty ? [] : store.selectedMenuMetricIDs
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !store.accounts.isEmpty {
                    HStack(spacing: 8) {
                        Picker("账号筛选", selection: Binding(get: { store.insightPreferences.filter }, set: { filter in
                            // AppKit can deliver a segmented action inside an active
                            // SwiftUI update. Apply it in the next main-actor turn.
                            Task { @MainActor in
                                var value = store.insightPreferences
                                guard value.filter != filter else { return }
                                value.filter = filter
                                store.updateInsightPreferences(value)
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
                            store.updateInsightPreferences(value)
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
                        if store.accounts.isEmpty {
                            emptyState
                        } else if list.groups.isEmpty {
                            VStack(spacing: 10) {
                                Text(emptyFilteredMessage).foregroundStyle(.secondary)
                                Button("查看全部账号") {
                                    var value = store.insightPreferences
                                    value.filter = .all
                                    value.codingOnly = false
                                    store.updateInsightPreferences(value)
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
            Button {
                Task { await store.refresh() }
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
        let fresh = reading?.isFresh(at: store.now) == true
        let expanded = expandedAccounts.contains(account.id)
        let presentation = accountPresentation(account)
        let identity = store.accountIdentityLabel(account)
        let identityHelp = store.accountIdentityHelp(account)
        let service = serviceSummary(account, reading: reading)
        let status = reading?.displayStatus(at: store.now)
        let statusTitle = status?.title ?? "等待首次读取"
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
                                    .fill(fresh ? Color.green : status == .needsAuth ? .orange : .secondary)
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
                Button { store.toggleFavorite(account) } label: {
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
                        Text(fresh ? "暂无可显示额度" : "当前未知")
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
                            smallMetric("点数", value: reading.unlimitedCredits ? "不限量" : formatted(reading.credits), fresh: fresh)
                            Spacer()
                            if let metric = menuMetrics.first(where: { $0.kind == .credits }) {
                                menuPinButton(metric, pinned: pinnedIDs.contains(metric.id))
                            }
                        }
                    }
                    if let count = ResetCardAvailability(reading: reading, at: store.now).availableCount {
                        smallMetric("重置卡", value: "\(count) 张", fresh: fresh)
                    }
                } else {
                    compactSummary(account: account, reading: reading, fresh: fresh)
                    ForEach(ClaudeResetDeadline.rows(account: account, reading: reading)) { deadline in
                        HStack(alignment: .firstTextBaseline) {
                            Text((fresh ? "" : "上次预计 · ") + deadline.label).foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Text(deadline.date.map { $0.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(Locale(identifier: "zh_CN"))) } ?? "未提供")
                                .monospacedDigit().foregroundStyle(fresh ? .primary : .secondary)
                        }
                        .font(.system(size: 10))
                        .accessibilityElement(children: .combine)
                        .help((fresh ? "" : "上次读数；") + deadline.label + "：" + (deadline.date.map { $0.formatted(date: .complete, time: .shortened) } ?? "未提供"))
                    }
                }
                if !fresh, !reading.detail.isEmpty, expanded || reading.hasVisibleQuota {
                    Text(reading.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(expanded ? nil : 1).help(reading.detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !fresh, let lastSuccess = reading.lastSuccessAt {
                    Text("上次成功读取 \(lastSuccess.formatted(date: .abbreviated, time: .standard))")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                }
                if expanded { accountDetails(account, reading: reading, fresh: fresh) }
            } else if expanded {
                sourceDetails(account)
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
                        compactSupplement("点数", value: reading.unlimitedCredits ? "不限量" : formatted(reading.credits), fresh: fresh)
                    }
                    if let count {
                        compactSupplement("重置卡", value: "\(count) 张", fresh: fresh)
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
        let title = HStack(spacing: 4) {
            Text((fresh ? "" : "上次 ") + name).font(.system(size: 11)).foregroundStyle(.secondary)
            if target != nil {
                Image(systemName: "chart.xyaxis.line").font(.system(size: 10)).foregroundStyle(.tint)
            }
        }
        let value = Text(window.displayValue)
            .font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
            .foregroundStyle(fresh ? quotaColor(window.remainingPercent) : .secondary)
        let hasBalance = !window.unlimited && (window.remainingPercent != nil || window.remaining != nil)
        let pace = QuotaUsageAnalysis.cyclePace(window: window, reading: reading, now: store.now)
        let spoken = (fresh ? "" : "上次记录，") + (hasBalance ? "剩余 " : "") + window.displayValue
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
            if !window.unlimited, let percent = window.remainingPercent {
                QuotaPaceTrack(remainingPercent: percent, tint: fresh ? quotaColor(percent) : .secondary, pace: pace)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        let label = fullTitle + "，" + spoken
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

    private func compactSupplement(_ label: String, value: String, fresh: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text((fresh ? "" : "上次 ") + label).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).foregroundStyle(fresh ? .primary : .secondary)
        }
        .font(.system(size: 11)).monospacedDigit()
        .accessibilityElement(children: .combine)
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
        let alerts = reading.visibleWindows.compactMap { $0.alert(at: store.now) }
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
        return Button { store.setMenuMetric(metric, enabled: !pinned) } label: {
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
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(window.title).font(.system(size: 12, weight: .medium))
                    if let model = window.model, !model.isEmpty {
                        Text(model).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if fresh, let alert = window.alert(at: store.now) {
                    alertLabel(alert)
                }
                Text(fresh ? window.displayValue : "当前未知")
                    .font(.system(size: fresh ? 19 : 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(fresh ? quotaColor(window.remainingPercent) : .secondary)
                    .accessibilityLabel((fresh ? window.displayValue : "当前未知") + (pace.map { "，" + $0.markerDescription } ?? ""))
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
            if fresh, !window.unlimited, let percent = window.remainingPercent {
                QuotaPaceTrack(remainingPercent: percent, tint: quotaColor(percent), pace: pace)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .help(pace?.markerDescription ?? window.title + "，剩余 " + window.displayValue)
            }
            HStack {
                if !fresh {
                    Text("上次 \(window.displayValue)")
                } else if let remaining = window.remaining, let limit = window.limit, window.unit != "percent" {
                    Text("\(formatted(remaining)) / \(formatted(limit)) \(window.unit)")
                }
                Spacer(minLength: 4)
                if let reset = window.resetsAt {
                    if fresh {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(countdown(to: reset, now: context.date)).monospacedDigit()
                        }
                        .help(reset.formatted(date: .complete, time: .complete))
                    } else {
                        Text("上次预计 \(reset.formatted(date: .abbreviated, time: .shortened)) 重置")
                            .monospacedDigit()
                    }
                }
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
            QuotaTrendView(window: window, reading: reading, now: store.now, expectedRange: store.trendRange)
        }
    }

    private func smallMetric(_ label: String, value: String, fresh: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label).foregroundStyle(.secondary)
            Text(fresh ? value : "当前未知").fontWeight(.medium).monospacedDigit()
            if !fresh { Text("上次 \(value)").foregroundStyle(.tertiary) }
        }.font(.system(size: 11))
    }

    private func accountDetails(_ account: AccountConfig, reading: AccountReading, fresh: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if let email = store.accountEmail(account) {
                Label(email, systemImage: "envelope")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .help(store.accountIdentityHelp(account))
                    .accessibilityLabel("邮箱，" + email)
            }
            sourceDetails(account)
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
        Button("移除此账号", role: .destructive) { store.remove(account) }
            .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary)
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
            VStack(alignment: .leading, spacing: 5) {
                Toggle("临期提醒", isOn: Binding(
                    get: { store.expiryAlertsEnabled },
                    set: { store.setExpiryAlertsEnabled($0) }
                ))
                .toggleStyle(.switch).controlSize(.small)
                Text("余量较多且临近重置时，在菜单栏下方提醒一次。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if !store.snapshotSources.isEmpty {
                ForEach(store.snapshotSources) { source in
                    VStack(alignment: .leading, spacing: 5) {
                        Toggle("自动加入新账号 · \(source.connection.name)", isOn: Binding(
                            get: { source.discoversAccounts },
                            set: { store.setAccountDiscovery(source.id, enabled: $0) }
                        ))
                        .toggleStyle(.switch).controlSize(.small)
                        if !source.excludedAccountIDs.isEmpty {
                            Button("恢复已移除的 \(source.excludedAccountIDs.count) 个账号") {
                                store.restoreExcludedAccounts(source.id)
                            }.buttonStyle(.link).font(.caption)
                        }
                        Button("断开此来源", role: .destructive) { store.disconnectSnapshotSource(source.id) }
                            .buttonStyle(.link).font(.caption)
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
        }
        .font(.subheadline).padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private var menuQuotaSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("菜单栏显示").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("已选 \(selectedMenuQuotaCount) 项")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Toggle("显示 Agent 前缀", isOn: Binding(
                get: { store.showsAgentPrefix },
                set: { store.setShowsAgentPrefix($0) }
            ))
            .toggleStyle(.switch).controlSize(.small)
            .help("例如 Codex 63%；关闭后仅显示数值。")
            if store.availableMenuMetrics.isEmpty {
                Text("暂无可显示的额度")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(store.orderedAccounts) { account in
                    let metrics = store.availableMenuMetrics.filter { $0.accountID == account.id }
                    if !metrics.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(store.accountIdentityLabel(account))
                                    .font(.system(size: 14, weight: .semibold))
                                    .lineLimit(2).truncationMode(.middle)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .help(store.accountIdentityHelp(account))
                                Text(account.displayService).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            ForEach(metrics) { metric in
                                Toggle(metric.windowLabel, isOn: Binding(
                                    get: { store.menuMetricSelected(metric) },
                                    set: { store.setMenuMetric(metric, enabled: $0) }
                                ))
                                .font(.system(size: 11)).toggleStyle(.switch).controlSize(.mini)
                                .accessibilityLabel("\(store.accountIdentityLabel(account)) · \(account.displayService) · \(metric.windowLabel)，在菜单栏显示")
                            }
                        }
                    }
                }
            }
        }
    }

    private var selectedMenuQuotaCount: Int {
        store.availableMenuMetrics.filter {
            store.menuMetricSelected($0)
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
                store.markInsightsRead()
            } label: {
                Label(store.unreadInsightCount > 0 ? "提醒 \(store.unreadInsightCount)" : "提醒", systemImage: store.unreadInsightCount > 0 ? "bell.badge" : "bell")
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
        return percent <= 10 ? .red : percent <= 25 ? .orange : .accentColor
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
        let baseService = AccountConfig.splitNumberedLabel(account.displayService).base
        switch baseService {
        case "Codex", "ChatGPT", "OpenAI":
            return ("terminal", .primary)
        case "Claude Code", "Claude", "Anthropic":
            return ("sparkle", Color(red: 0.73, green: 0.43, blue: 0.30))
        case "Grok Build":
            return ("bolt", .purple)
        case "Grok Bot", "GrokBot":
            return ("bubble.left.and.bubble.right", .indigo)
        case "Cursor":
            return ("cursorarrow", .primary)
        case "Gemini CLI", "Antigravity CLI", "AG CLI":
            return ("chevron.left.forwardslash.chevron.right", Color(red: 0.259, green: 0.522, blue: 0.957))
        case "Gemini API":
            return ("cpu", Color(red: 0.259, green: 0.522, blue: 0.957))
        case "Google", "Gemini", "Gemini Web":
            return ("sparkles", Color(red: 0.259, green: 0.522, blue: 0.957))
        case "Antigravity":
            return ("diamond", Color(red: 0.486, green: 0.227, blue: 0.929))
        case "TodayAI", "TodayAI 中国版", "TodayAI 全球版":
            return ("sun.max", Color(red: 0.055, green: 0.647, blue: 0.914))
        default:
            let key = AccountDisplayOrder.providerKey(
                product: product ?? (account.provider == .snapshot ? nil : account.provider.rawValue),
                provider: account.displayService,
                sourceID: account.orderingSourceID
            )
            switch key {
            case "openai": return ("terminal", .primary)
            case "anthropic": return ("sparkle", Color(red: 0.73, green: 0.43, blue: 0.30))
            case "xai": return ("bolt", .purple)
            case "cursor": return ("cursorarrow", .primary)
            case "google": return ("sparkles", Color(red: 0.259, green: 0.522, blue: 0.957))
            case "antigravity": return ("diamond", Color(red: 0.486, green: 0.227, blue: 0.929))
            case "today": return ("sun.max", Color(red: 0.055, green: 0.647, blue: 0.914))
            default:
                switch account.provider {
                case .codex: return (account.provider.symbol, .primary)
                case .claude: return (account.provider.symbol, Color(red: 0.73, green: 0.43, blue: 0.30))
                case .grok: return (account.provider.symbol, .purple)
                case .snapshot: return (account.provider.symbol, .blue)
                }
            }
        }
    }

}
