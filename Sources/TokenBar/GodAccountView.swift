import AppKit
import SwiftUI

struct GodSyncProgress: Equatable {
    let title: String
    let nextAttempt: String?
    let retryPending: Bool

    init(syncing: Bool, pending: Int, lastSynced: Date?, retryAt: Date?, now: Date, calendar: Calendar = .current) {
        func time(_ date: Date) -> String {
            let parts = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: date)
            let prefix = calendar.isDate(date, inSameDayAs: now) ? "" : "\(parts.month ?? 0)/\(parts.day ?? 0) "
            return prefix + String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        }
        if let retryAt, retryAt > now, !syncing {
            nextAttempt = "下次尝试 " + time(retryAt)
            retryPending = true
        } else {
            nextAttempt = nil
            retryPending = false
        }
        if syncing { title = "正在同步…" }
        else if pending > 0 { title = "待同步 \(pending) 项" }
        else if retryPending { title = "等待重试" }
        else if let lastSynced { title = "上次同步 " + time(lastSynced) }
        else { title = "等待同步" }
    }
}

struct GodAccountView: View {
    @ObservedObject var cloud: GodWorkspace
    @ObservedObject var authentication: GodAuthentication
    @State private var origin: String
    @State private var configurationError: String?
    init(cloud: GodWorkspace) {
        self.cloud = cloud
        self.authentication = cloud.authentication
        self._origin = State(initialValue: cloud.authentication.connection?.origin ?? GodConnection.defaultOrigin)
    }
    var body: some View {
        let generation = cloud.store.profileGeneration
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "person.crop.circle").foregroundStyle(PanelStyle.tint).frame(width: 15)
                Text("God 工作台").font(.system(size: 13, weight: .semibold))
                Spacer()
                if let user = authentication.user {
                    Text(user.label).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(user.label)
                }
            }
            if authentication.user != nil {
                Toggle("同步账号开关、名称前缀与提醒", isOn: Binding(get: { cloud.syncSwitches }, set: {
                    guard cloud.store.profileGeneration == generation, !cloud.store.isStopped else { return }
                    cloud.setSyncSwitches($0)
                }))
                .controlSize(.small)
                if let retry = cloud.syncRetryAt {
                    TimelineView(.explicit([Date(), retry].sorted())) { context in
                        syncControls(at: context.date, generation: generation)
                    }
                } else {
                    syncControls(at: Date(), generation: generation)
                }
                Text("菜单栏组合和当前选择仅保存在这台 Mac。")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !cloud.syncSwitches {
                    Text("账号资料和历史仍会同步。")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if authentication.needsAuthenticationMigration && !authentication.isSigningIn {
                    HStack {
                        Button("更新登录") { authentication.migrateAuthentication() }
                        Text("确认完成前保留当前登录。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if authentication.isSigningIn {
                Text("在 God 页面完成 Passkey 登录并确认此设备。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let code = authentication.userCode {
                    HStack {
                        Text(code).font(.system(.body, design: .monospaced).weight(.semibold))
                            .textSelection(.enabled).padding(.horizontal, 9).padding(.vertical, 5)
                            .background(PanelStyle.secondarySurface, in: RoundedRectangle(cornerRadius: 6))
                        Button("复制确认码") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(code, forType: .string) }
                        Spacer()
                    }
                }
                HStack {
                    ProgressView().controlSize(.small)
                    Button("打开 God 页面") { authentication.openVerification() }.disabled(authentication.verificationURL == nil)
                    Spacer(); Button("取消") { authentication.cancelSignIn() }
                }
            } else if authentication.user == nil {
                Text("登录后可在不同 Mac 间同步账号、额度和重置历史。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("工作台 HTTPS 地址", text: $origin)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("God 工作台地址")
                    if authentication.connection != nil || origin.trimmingCharacters(in: .whitespacesAndNewlines) != GodConnection.defaultOrigin {
                        Button("重置") {
                            Self.resetConnection(authentication, origin: &origin, configurationError: &configurationError)
                        }
                        .buttonStyle(.link).font(.caption)
                        .help("恢复默认工作台地址并清除未完成的配置")
                    }
                }
                Button {
                    do {
                        try authentication.configure(origin)
                        origin = authentication.connection?.origin ?? origin
                        configurationError = nil
                        authentication.signIn()
                    } catch { configurationError = (error as? GodError ?? .invalidResponse).localizedDescription }
                } label: { Label("使用 God Passkey 登录", systemImage: "person.badge.key.fill") }
                .buttonStyle(.borderedProminent)
            }
            if let message = configurationError ?? authentication.message {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = cloud.syncMessage {
                Text(problem).font(.caption).foregroundStyle(PanelStyle.caution).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = cloud.quotaMessage {
                Text(problem).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: authentication.connection?.origin) { _, saved in
            if let saved, !saved.isEmpty { origin = saved }
        }
    }

    private func syncControls(at date: Date, generation: Int) -> some View {
        let progress = GodSyncProgress(syncing: cloud.isSyncing, pending: cloud.pendingRecordCount,
                                       lastSynced: cloud.lastSynced, retryAt: cloud.syncRetryAt, now: date)
        return HStack(spacing: 10) {
            if cloud.isSyncing { ProgressView().controlSize(.mini) }
            VStack(alignment: .leading, spacing: 2) {
                Text(progress.title).font(.caption).foregroundStyle(.secondary)
                if let retry = progress.nextAttempt {
                    Text(retry).font(.caption2).foregroundStyle(PanelStyle.caution)
                }
            }
            .monospacedDigit()
            Spacer(minLength: 0)
            Button("立即同步") {
                Task {
                    guard cloud.store.profileGeneration == generation, !cloud.store.isStopped else { return }
                    await cloud.synchronize()
                }
            }
            .disabled(!cloud.syncIsAvailable || progress.retryPending)
            .help(progress.nextAttempt ?? "立即同步此工作台的改动")
            Button("退出登录") { authentication.signOut() }.buttonStyle(.link)
        }
    }

    @MainActor
    static func resetConnection(_ authentication: GodAuthentication, origin: inout String, configurationError: inout String?) {
        do {
            try authentication.clearConnection()
            origin = GodConnection.defaultOrigin
            configurationError = nil
        } catch {
            configurationError = (error as? GodError ?? .storage).localizedDescription
        }
    }
}

/// Whether the menu-bar panel is on screen, plus the small amount of panel
/// state that should survive closing it. NSPopover keeps its hosting view alive
/// after it closes, so the dashboard is only mounted while the panel is shown;
/// otherwise every per-second countdown keeps re-laying out the whole hidden
/// account list in the background.
@MainActor
final class DashboardPanelState: ObservableObject {
    @Published var isVisible = false
    @Published var isPinned = false
    @Published var availableScreenSize: CGSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
    var section: DashboardSection = .accounts
    var expandedAccounts: Set<UUID> = []
    var onOpenStandaloneWindow: ((DashboardSection) -> Void)?
}

struct GodDashboardRoot: View {
    @ObservedObject var cloud: GodWorkspace
    @ObservedObject var panel: DashboardPanelState
    var onPanelSizeChange: (CGSize) -> Void
    var body: some View {
        if panel.isVisible {
            DashboardView(store: cloud.store, cloud: cloud, panel: panel, onPanelSizeChange: onPanelSizeChange)
        } else {
            let size = panel.section.panelSize(available: panel.availableScreenSize)
            Color.clear.frame(width: size.width, height: size.height)
        }
    }
}
