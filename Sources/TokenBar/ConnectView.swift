import AppKit
import SwiftUI

/// A transport change discards credentials, paths and single-account selectors
/// belonging to the former source. Validation uses the same parser as collection.
struct ConnectionDraft {
    let provider: ProviderKind
    let method: ConnectionMethod
    var location: String
    var secret = ""
    var sourceAccountID = ""
    var sshHost = ""
    var sshUseSudo = false
    var serviceLabel = ""
    var discoversAccounts = false

    init(_ provider: ProviderKind = .codex, method: ConnectionMethod? = nil) {
        self.provider = provider
        switch provider {
        case .codex: self.method = .localFile
        case .claude: self.method = method ?? .keychain
        case .grok: self.method = .grokCLI
        case .snapshot: self.method = method ?? .snapshotFile
        }
        location = self.method == .keychain ? "Claude Code-credentials" : (provider.defaultPath as NSString).abbreviatingWithTildeInPath
    }

    var config: AccountConfig {
        let label = serviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let custom = provider == .snapshot && !label.isEmpty ? label : nil
        let path = location.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFile = [.localFile, .snapshotFile, .grokCLI].contains(method)
        return AccountConfig(
            provider: provider, name: custom ?? provider.title, method: method,
            location: isFile ? (path as NSString).expandingTildeInPath : path,
            sourceAccountID: discoversAccounts ? "" : sourceAccountID.trimmingCharacters(in: .whitespacesAndNewlines),
            sshHost: method == .snapshotSSH ? sshHost.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            sshUseSudo: method == .snapshotSSH ? sshUseSudo : nil, serviceLabel: custom
        )
    }

    var validationError: String? {
        let candidate = config
        guard candidate.name.count <= 80 else { return "来源名称最多 80 个字。" }
        guard !candidate.location.isEmpty else { return nil }
        if method == .snapshotSSH && candidate.sshHost?.isEmpty == true { return nil }
        guard (try? candidate.connection) != nil else {
            switch method {
            case .snapshotURL: return "请填写 HTTPS 地址，移除用户名、密码、查询参数和片段。"
            case .snapshotSSH: return "请检查 SSH 主机别名，远程路径需以 / 开头。"
            case .keychain: return "请检查钥匙串服务名称。"
            default: return "请填入绝对路径，或点「选择…」指定文件。"
            }
        }
        return nil
    }

    var isComplete: Bool {
        !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (method != .snapshotSSH || !sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) &&
        validationError == nil
    }
}

struct ConnectView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ConnectionDraft()
    @State private var isConnecting = false
    @State private var errorMessage: String?
    private let generation: Int

    init(store: AppStore) {
        self.store = store
        generation = store.profileGeneration
    }

    private var isCurrent: Bool {
        store.profileGeneration == generation && !store.isStopped && !store.isDemo && !store.accountsReadFailed
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("添加账号").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24).background(PanelStyle.secondarySurface, in: Circle())
                }
                .buttonStyle(.plain).disabled(isConnecting).accessibilityLabel("取消添加账号")
            }
            .padding(.horizontal, 18).padding(.vertical, 13)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if draft.provider != .snapshot {
                        HStack(spacing: 10) {
                            Image(systemName: "macbook").font(.system(size: 18)).foregroundStyle(PanelStyle.tint)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("使用本机登录").fontWeight(.semibold)
                                Text("扫描并添加 Codex、Claude 和 Grok").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Button("一键扫描接入") { Task { await autoConnectLocal() } }
                                .controlSize(.small)
                        }
                        .tokenSurface()
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        Text(draft.provider == .snapshot ? "选择服务" : "单独接入")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                        Picker("服务", selection: Binding(get: { draft.provider }, set: { provider in
                            draft = ConnectionDraft(provider)
                            errorMessage = nil
                        })) {
                            Text("Codex").tag(ProviderKind.codex)
                            Text("Claude").tag(ProviderKind.claude)
                            Text("Grok").tag(ProviderKind.grok)
                            Text("JSON").tag(ProviderKind.snapshot)
                        }
                        .pickerStyle(.segmented).labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 11) {
                        Label(draft.provider.title, systemImage: draft.provider.symbol)
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(PanelStyle.tint)
                        Text(providerDescription).foregroundStyle(.secondary)
                        if draft.provider == .claude || draft.provider == .snapshot {
                            Picker("接入方式", selection: Binding(get: { draft.method }, set: { method in
                                draft = ConnectionDraft(draft.provider, method: method)
                                errorMessage = nil
                            })) {
                                if draft.provider == .claude {
                                    Text("钥匙串").tag(ConnectionMethod.keychain)
                                    Text("凭据文件").tag(ConnectionMethod.localFile)
                                } else {
                                    Text("本地文件").tag(ConnectionMethod.snapshotFile)
                                    Text("HTTPS").tag(ConnectionMethod.snapshotURL)
                                    Text("SSH").tag(ConnectionMethod.snapshotSSH)
                                }
                            }
                            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                        }
                        Divider()
                        sourceFields
                        if draft.provider == .snapshot { snapshotFields }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tokenSurface()
                    Label(privacyText, systemImage: "lock.shield")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .disabled(isConnecting)
            }
            if let error = draft.validationError ?? errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(PanelStyle.low)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
            Divider()
            HStack {
                Button("取消") { dismiss() }.disabled(isConnecting).keyboardShortcut(.cancelAction)
                Spacer()
                if isConnecting { ProgressView().controlSize(.small) }
                Button(isConnecting ? "正在验证…" : "验证并添加") { Task { await connect() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(isConnecting || !isCurrent || !draft.isComplete)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .font(.system(size: 12))
        .tint(PanelStyle.tint)
        .frame(width: 440, height: 510)
        .background(PanelStyle.background)
        .interactiveDismissDisabled(isConnecting)
    }

    @ViewBuilder private var sourceFields: some View {
        switch draft.method {
        case .keychain:
            sourceTextField("钥匙串服务名称", placeholder: "Claude Code-credentials", text: $draft.location)
            Button("使用 Claude Code 默认服务") { draft.location = "Claude Code-credentials" }
                .buttonStyle(.link).font(.caption)
            Text("如读取被拒绝，可在「钥匙串访问」中授权，或改用凭据文件。")
                .font(.caption).foregroundStyle(.secondary)
        case .snapshotSSH:
            sourceTextField("SSH 主机别名", placeholder: "本机 SSH 配置中的主机别名", text: $draft.sshHost)
            sourceTextField("远程 JSON 文件绝对路径", placeholder: "/var/lib/agent/usage.json", text: $draft.location)
            Toggle("使用已有 sudo 只读权限", isOn: $draft.sshUseSudo).toggleStyle(.checkbox)
        case .snapshotURL:
            sourceTextField("额度 JSON 地址", placeholder: "https://example.com/usage.json", text: $draft.location)
            VStack(alignment: .leading, spacing: 5) {
                Text("Bearer Token（可选）").font(.caption.weight(.medium))
                SecureField("服务需要验证时填写", text: $draft.secret)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Bearer Token（可选）")
            }
        default:
            let title = draft.method == .grokCLI ? "Grok 可执行文件" : draft.provider == .snapshot ? "额度 JSON 文件" : "登录凭据文件"
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(title).font(.caption.weight(.medium))
                    Spacer()
                    if draft.provider != .snapshot {
                        Button("使用默认位置") { draft.location = ConnectionDraft(draft.provider, method: draft.method).location }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                HStack(spacing: 7) {
                    TextField("/path/to/file", text: $draft.location)
                        .font(.system(size: 11, design: .monospaced))
                        .textFieldStyle(.roundedBorder).accessibilityLabel(title)
                    Button("选择…") { chooseFile() }.controlSize(.small)
                }
                Text(sourceHint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var snapshotFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Toggle("自动加入此来源的新账号", isOn: $draft.discoversAccounts).toggleStyle(.checkbox)
            sourceTextField(draft.discoversAccounts ? "来源名称（可选）" : "服务名称（可选）",
                            placeholder: "Codex、Claude、公司 Agent", text: $draft.serviceLabel)
            if !draft.discoversAccounts {
                sourceTextField("数据源账号 ID（多账号文件必填）", placeholder: "单账号来源可留空", text: $draft.sourceAccountID)
            }
        }
    }

    private func sourceTextField(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.medium))
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder).accessibilityLabel(title)
        }
    }

    private var providerDescription: String {
        switch draft.provider {
        case .codex: return "从已登录的 Codex 查询订阅额度、附加额度和点数。"
        case .claude: return "使用 Claude Code 已有登录，读取账号的额度窗口。"
        case .grok: return "通过本机已登录的 Grok CLI 查询额度。"
        case .snapshot: return "使用本地文件、HTTPS 或 SSH 接入自己的额度数据。"
        }
    }

    private var sourceHint: String {
        switch draft.provider {
        case .codex, .claude: return "请先在客户端登录。多个账号需分别选择各自的凭据文件。"
        case .grok: return "请选择你信任的 Grok CLI，添加时会运行额度查询。"
        case .snapshot: return "额度文件需包含采集时间，过期数据会标为历史记录。"
        }
    }

    private var privacyText: String {
        switch draft.method {
        case .snapshotURL: return "请求直接发往填写的地址。凭据保存在本机钥匙串。"
        case .snapshotSSH: return "使用本机已信任、可免交互连接的 SSH，仅读取指定文件。"
        default: return "仅在你选择接入后读取来源，登录凭据保留在本机。"
        }
    }

    @MainActor private func autoConnectLocal() async {
        guard isCurrent, !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        errorMessage = nil
        let before = Set(store.accounts.map(\.id))
        await store.accountRegistry.connectLocalAccounts()
        guard isCurrent else { return }
        let added = store.accounts.contains { !before.contains($0.id) && $0.provider != .snapshot }
        if added { dismiss() }
        else { errorMessage = store.issues.first { $0.key == .localConnectionFailed }?.text ?? "未发现可新增的本机登录。请先登录客户端，或单独接入。" }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        let method = draft.method, provider = draft.provider
        panel.title = method == .grokCLI ? "选择 Grok CLI" : "选择数据源文件"
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        let candidate = (draft.location.isEmpty ? provider.defaultPath : draft.location) as NSString
        if !candidate.isEqual(to: "") {
            panel.directoryURL = URL(fileURLWithPath: candidate.expandingTildeInPath).deletingLastPathComponent()
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard isCurrent, draft.method == method, draft.provider == provider else { return }
            if response == .OK, let url = panel.url { draft.location = url.path }
        }
    }

    @MainActor private func connect() async {
        guard isCurrent, !isConnecting, draft.isComplete else { return }
        isConnecting = true
        defer { isConnecting = false }
        errorMessage = nil
        let config = draft.config
        let secret = draft.method == .snapshotURL && !draft.secret.isEmpty ? draft.secret : nil
        do {
            if draft.provider == .snapshot && draft.discoversAccounts {
                try await store.accountRegistry.connectSnapshotSource(config, secret: secret)
            } else {
                try await store.accountRegistry.connect(config, secret: secret)
            }
            guard isCurrent else { return }
            draft.secret = ""
            dismiss()
        } catch let error as ProviderError {
            errorMessage = error.message
        } catch {
            errorMessage = "连接未完成，请检查数据源后重试。"
        }
    }
}
