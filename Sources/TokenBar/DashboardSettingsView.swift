import AppKit
import SwiftUI

private struct SettingsSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label.accessibilityHidden(true)
            Spacer(minLength: 8)
            Toggle(configuration).labelsHidden().toggleStyle(.switch)
        }
    }
}

private struct SettingsRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 8)
            configuration.content
        }
    }
}

struct DashboardSettingsView: View {
    @ObservedObject var store: AppStore
    let cloud: GodWorkspace?
    let onDisconnect: (SnapshotSource) -> Void
    var onOpenMCPSettings: (() -> Void)? = nil
    @State private var diagnosticsCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let paused = store.accountRegistry.disabledAccounts
            if !paused.isEmpty {
                settingsSection("已关闭账号", icon: "pause.circle") {
                    ForEach(paused) { account in
                        HStack {
                            accountLabel(account)
                            Spacer(minLength: 6)
                            Button("重新启用") { store.accountRegistry.setAccountEnabled(account, enabled: true) }
                                .accessibilityLabel("重新启用 " + store.accountRegistry.accountIdentityLabel(account))
                        }
                    }
                }
            }
            settingsSection("通用", icon: "gearshape") {
                if !store.isDemo {
                    Toggle("登录时启动", isOn: Binding(get: { store.launchAtLogin }, set: store.setLaunchAtLogin))
                }
                LabeledContent("自动刷新") {
                    Picker("自动刷新间隔", selection: Binding(get: { store.refreshSeconds }, set: store.updateRefreshInterval)) {
                        ForEach(AppStore.refreshIntervals, id: \.self) { seconds in
                            Text("\(Int(seconds)) 秒").tag(seconds)
                        }
                    }
                    .labelsHidden().frame(width: 102, alignment: .trailing)
                }
                if !store.isDemo { LocalHistorySettingsView(store: store) }
            }
            noticeSettings
            if let cloud, !store.isDemo {
                GodAccountView(cloud: cloud).tokenSurface()
            }
            if !store.snapshotSources.isEmpty {
                settingsSection("数据来源", icon: "externaldrive.connected.to.line.below") {
                    ForEach(store.snapshotSources) { source in
                        Toggle("自动加入新账号 · \(source.connection.name)", isOn: Binding(
                            get: { source.discoversAccounts },
                            set: { store.accountRegistry.setAccountDiscovery(source.id, enabled: $0) }))
                        HStack {
                            if !source.excludedAccountIDs.isEmpty {
                                Button("恢复已移除的 \(source.excludedAccountIDs.count) 个账号") {
                                    store.accountRegistry.restoreExcludedAccounts(source.id)
                                }
                            }
                            Spacer()
                            Button("断开此来源", role: .destructive) { onDisconnect(source) }
                                .foregroundStyle(PanelStyle.low)
                        }
                        .buttonStyle(.link).font(.caption)
                        if source.id != store.snapshotSources.last?.id { Divider() }
                    }
                }
            }
            menuMetrics
            if let onOpenMCPSettings {
                settingsSection("MCP 与 Agent 接入", icon: "point.3.connected.trianglepath.dotted") {
                    Text("通过本机只读 stdio MCP 向 Codex、Claude Code、Antigravity、Gemini CLI 提供脱敏额度快照。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("管理 MCP 令牌与自检") { onOpenMCPSettings() }
                        .buttonStyle(.bordered)
                }
            }
            if Bundle.main.object(forInfoDictionaryKey: "TokenBarAppGroup") is String {
                settingsSection("桌面小组件", icon: "square.grid.2x2") {
                    Text("桌面右键 → 编辑小组件 → TokenBar")
                    Text("小号优先显示紧急账号，中号和大号按优先级与服务商排列。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button {
                let report = Diagnostics.shared.report(persistence: store.persistence, polling: store.refreshScheduler.diagnosticsPollingState)
                NSPasteboard.general.clearContents()
                diagnosticsCopied = NSPasteboard.general.setString(report, forType: .string)
            } label: {
                Label(diagnosticsCopied ? "已复制" : "复制脱敏诊断", systemImage: diagnosticsCopied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.link).font(.caption).padding(.horizontal, 4)
            .task(id: diagnosticsCopied) {
                guard diagnosticsCopied else { return }
                do {
                    try await Task.sleep(for: .seconds(2))
                    diagnosticsCopied = false
                } catch {}
            }
        }
        .font(.system(size: 12))
        .toggleStyle(SettingsSwitchStyle())
        .labeledContentStyle(SettingsRowStyle())
        .controlSize(.small).tint(PanelStyle.tint)
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).foregroundStyle(PanelStyle.tint).frame(width: 15)
            Text(title)
        }
        .font(.system(size: 13, weight: .semibold))
    }

    private func settingsSection<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionTitle(title, icon: icon)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
    }

    private func accountLabel(_ account: AccountConfig) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(store.accountRegistry.accountIdentityLabel(account))
                .fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                .help(store.accountRegistry.accountIdentityHelp(account))
            Text(account.displayService).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func noticeBinding<Value>(_ keyPath: WritableKeyPath<NoticePreferences, Value>) -> Binding<Value> {
        Binding(get: { store.noticePreferences[keyPath: keyPath] }, set: { value in
            var preferences = store.noticePreferences
            preferences[keyPath: keyPath] = value
            store.storeInsights.updateNoticePreferences(preferences)
        })
    }

    private var noticeSettings: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle(isOn: noticeBinding(\.enabled)) {
                sectionTitle("菜单栏提醒", icon: "bell")
            }
            VStack(alignment: .leading, spacing: 9) {
                Divider()
                Toggle("临近重置且仍有余量", isOn: noticeBinding(\.useBeforeReset))
                HStack {
                    Picker("重置前提醒", selection: noticeBinding(\.resetHours)) {
                        ForEach(NoticePreferences.resetHourOptions, id: \.self) { Text("\($0) 小时").tag($0) }
                    }
                    .fixedSize()
                    Spacer()
                    Stepper("剩余至少 \(store.noticePreferences.resetMinimumPercent)%",
                            value: noticeBinding(\.resetMinimumPercent), in: NoticePreferences.resetMinimumPercentRange, step: 10)
                        .fixedSize()
                }
                .font(.caption).foregroundStyle(.secondary)
                .disabled(!store.noticePreferences.useBeforeReset)
                HStack(spacing: 24) {
                    Toggle("余量不足", isOn: noticeBinding(\.lowBalance))
                    Toggle("进入新周期", isOn: noticeBinding(\.newCycle))
                }
                HStack(spacing: 24) {
                    Toggle("重置卡即将到期", isOn: noticeBinding(\.resetCardExpiry))
                    Toggle("账号需要登录", isOn: noticeBinding(\.needsLogin))
                }
            }
            .disabled(!store.noticePreferences.enabled)
            Divider()
            NoticeRuleEditor(store: store)
                .id(store.isDemo)
            Divider()
            LabeledContent("静默时段") {
                HStack(spacing: 5) {
                    hourPicker("静默开始", binding: noticeBinding(\.quietStart))
                    Text("至").font(.caption)
                    hourPicker("结束", binding: noticeBinding(\.quietEnd))
                }
            }
            .disabled(!store.noticePreferences.enabled)
            LabeledContent("静默与日历时区") {
                Picker("静默与日历时区", selection: Binding(get: { store.calendarTimeZoneID }, set: store.setCalendarTimeZone)) {
                    ForEach(ResetTimeZoneCatalog.options) { option in Text(option.title).tag(option.id) }
                }
                .labelsHidden().frame(width: 120, alignment: .trailing)
            }
            Text("开始与结束相同表示不静默。").font(.caption).foregroundStyle(.secondary)
        }
        .tokenSurface()
    }

    private func hourPicker(_ title: String, binding: Binding<Int>) -> some View {
        Picker(title, selection: binding) {
            ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
        }
        .labelsHidden().fixedSize()
    }

    private var menuMetrics: some View {
        let metrics = store.menuBarPresenter.availableMenuMetrics
        let groups = MenuQuotaSettingsGroup.groups(accounts: store.orderedAccounts, metrics: metrics)
        let selection = store.menuBarPresenter.effectiveMenuSelection
        let selectedCount = metrics.filter { selection.contains($0.id) }.count
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                sectionTitle("菜单栏显示", icon: "menubar.rectangle")
                Spacer()
                if let active = store.menuPresetsController.active {
                    Text(active.name + (store.menuPresetsController.isModified ? " · 已修改" : ""))
                        .lineLimit(1).foregroundStyle(.secondary)
                    if store.menuPresetsController.isModified {
                        Button("保存") { store.menuPresetsController.saveActive() }.buttonStyle(.link)
                    }
                }
                Text("已选 \(selectedCount) 项").monospacedDigit().fixedSize()
            }
            .font(.caption)
            Toggle("显示 Agent 图标", isOn: Binding(get: { store.showsAgentPrefix }, set: store.menuBarPresenter.setShowsAgentPrefix))
                .help("关闭后仅显示数值。")
            if metrics.isEmpty { Text("暂无可显示的额度").font(.caption).foregroundStyle(.secondary) }
            ForEach(groups) { group in
                Divider()
                accountLabel(group.account)
                MetricFlowLayout(horizontalSpacing: 14, verticalSpacing: 7) {
                    ForEach(group.metrics) { metric in
                        Toggle(metric.windowLabel, isOn: Binding(
                            get: { selection.contains(metric.id) },
                            set: { store.menuBarPresenter.setMenuMetric(metric, enabled: $0) }))
                            .font(.caption).toggleStyle(.checkbox)
                            .lineLimit(1).frame(maxWidth: 284, alignment: .leading)
                            .accessibilityLabel("\(metric.accountName) · \(group.account.displayService) · \(metric.windowLabel)，在菜单栏显示")
                    }
                }
            }
        }
        .tokenSurface()
    }
}

/// Both entry points edit the same two inbox rules. Re-read unrelated preferences
/// on save so an open draft cannot undo changes made from a second window.
struct NoticeRuleEditor: View {
    @ObservedObject var store: AppStore
    let onSave: (() -> Void)?
    @State private var thresholds: String
    @State private var expiryHours: Int
    @State private var error: String?
    private let generation: Int
    private let demo: Bool

    init(store: AppStore, onSave: (() -> Void)? = nil) {
        self.store = store
        self.onSave = onSave
        generation = store.profileGeneration
        demo = store.isDemo
        _thresholds = State(initialValue: Self.text(store.insightPreferences.thresholds))
        _expiryHours = State(initialValue: store.insightPreferences.expiryHours)
    }

    private static func text(_ values: [Int]) -> String { values.map(String.init).joined(separator: ", ") }

    static func parsedThresholds(_ input: String) -> [Int]? {
        let parts = input.components(separatedBy: CharacterSet(charactersIn: ",， ")).filter { !$0.isEmpty }
        let numbers = parts.compactMap(Int.init)
        guard !numbers.isEmpty, numbers.count == parts.count, numbers.count <= 5,
              numbers.allSatisfy({ (1...99).contains($0) }) else { return nil }
        return numbers
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            LabeledContent(onSave == nil ? "低余量阈值（%）" : "余量阈值（%）") {
                HStack {
                    if onSave == nil, thresholds != Self.text(store.insightPreferences.thresholds) {
                        Button("应用", action: apply).buttonStyle(.link)
                    }
                    TextField("20, 10", text: $thresholds)
                        .accessibilityLabel("低余量阈值（%）")
                        .textFieldStyle(.roundedBorder).frame(width: 120)
                        .onSubmit(apply)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(PanelStyle.low) }
            LabeledContent(onSave == nil ? "重置卡提前提醒" : "卡片到期前") {
                Picker("重置卡提前提醒", selection: $expiryHours) {
                    ForEach([6, 12, 24, 48], id: \.self) { Text("\($0) 小时").tag($0) }
                }
                .labelsHidden().frame(width: 120, alignment: .trailing)
                .onChange(of: expiryHours) { _, hours in
                    guard onSave == nil, isCurrent, hours != store.insightPreferences.expiryHours else { return }
                    var value = store.insightPreferences
                    value.expiryHours = hours
                    store.storeInsights.updateInsightPreferences(value)
                }
            }
            if onSave != nil {
                HStack {
                    Text("多个阈值用逗号分隔，最多 5 个。").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("保存提醒设置", action: apply)
                }
            }
        }
        .controlSize(.small)
        .labeledContentStyle(SettingsRowStyle())
        .font(.system(size: 12))
        .onChange(of: store.insightPreferences.thresholds) { _, values in thresholds = Self.text(values); error = nil }
        .onChange(of: store.insightPreferences.expiryHours) { _, value in expiryHours = value }
    }

    private var isCurrent: Bool { !store.isStopped && store.profileGeneration == generation && store.isDemo == demo }

    private func apply() {
        guard isCurrent else { return }
        guard let numbers = Self.parsedThresholds(thresholds) else {
            error = "阈值请填 1–99 的整数，最多 5 个。"
            return
        }
        var value = store.insightPreferences
        value.thresholds = numbers
        if onSave != nil { value.expiryHours = expiryHours }
        store.storeInsights.updateInsightPreferences(value)
        thresholds = Self.text(store.insightPreferences.thresholds)
        error = nil
        onSave?()
    }
}
