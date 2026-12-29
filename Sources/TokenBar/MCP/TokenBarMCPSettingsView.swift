import AppKit
import SwiftUI

private enum TokenBarMCPClientTemplate: String, CaseIterable, Identifiable {
    case codex = "Codex"
    case claudeCode = "Claude Code"
    case antigravity = "Antigravity"
    case geminiCLI = "Gemini CLI"

    var id: String { rawValue }

    func snippet(binaryPath: String, tokenPlaceholder: String) -> String {
        switch self {
        case .codex:
            return """
            [mcp_servers.tokenbar]
            command = "\(binaryPath)"
            args = ["mcp"]
            env = { TOKENBAR_MCP_TOKEN = "\(tokenPlaceholder)" }
            """
        case .claudeCode:
            return """
            claude mcp add tokenbar -e TOKENBAR_MCP_TOKEN=\(tokenPlaceholder) -- "\(binaryPath)" mcp
            """
        case .antigravity:
            return """
            {
              "mcpServers": {
                "tokenbar": {
                  "command": "\(binaryPath)",
                  "args": ["mcp"],
                  "env": {
                    "TOKENBAR_MCP_TOKEN": "\(tokenPlaceholder)"
                  }
                }
              }
            }
            """
        case .geminiCLI:
            return """
            {
              "mcpServers": {
                "tokenbar": {
                  "command": "\(binaryPath)",
                  "args": ["mcp"],
                  "env": {
                    "TOKENBAR_MCP_TOKEN": "\(tokenPlaceholder)"
                  }
                }
              }
            }
            """
        }
    }
}

struct TokenBarMCPSettingsView: View {
    @ObservedObject var store: AppStore
    @State private var connectionStore: TokenBarMCPConnectionStore
    @State private var connections: [TokenBarMCPConnectionRecord] = []
    @State private var newClientName: String = ""
    @State private var revealedToken: (clientName: String, rawToken: String)?
    @State private var selectedTemplate: TokenBarMCPClientTemplate = .codex
    @State private var copiedTemplate = false
    @State private var copiedToken = false
    @State private var errorMessage: String?
    @State private var selfTestReport: TokenBarMCPSelfTestReport?

    init(store: AppStore, baseDirectory: URL = TokenBarMCPConnectionStore.defaultBaseDirectory()) {
        self.store = store
        self._connectionStore = State(initialValue: TokenBarMCPConnectionStore(directory: baseDirectory))
    }

    private var executablePath: String {
        Bundle.main.executableURL?.path ?? "/Applications/TokenBar.app/Contents/MacOS/TokenBar"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            overviewSection
            if let revealed = revealedToken {
                oneTimeTokenBanner(clientName: revealed.clientName, rawToken: revealed.rawToken)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(PanelStyle.low)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelStyle.low.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }
            createTokenSection
            connectionsSection
            clientTemplatesSection
            unsupportedWebNotice
            selfTestSection
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .tint(PanelStyle.tint)
        .onAppear { reloadConnections() }
    }

    private var overviewSection: some View {
        let activeCount = connections.filter { $0.isActive(at: Date()) }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(PanelStyle.tint)
                Text("TokenBar 本机只读 MCP")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("活跃连接 \(activeCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("仅通过本机 stdio 提供脱敏额度快照、来源状态与历史趋势。绝不暴露认证令牌、Cookie、邮箱或本机凭据路径，不开放任何写入或付款能力。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
    }

    private func oneTimeTokenBanner(clientName: String, rawToken: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("已为「\(clientName)」生成一次性只读令牌（30 天有效）", systemImage: "key.fill")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("隐藏") { revealedToken = nil }
                    .buttonStyle(.link)
            }
            Text("此明文仅显示一次，磁盘仅保存 SHA-256 哈希。关闭后无法再次查看，如需更换请点击轮换。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(rawToken)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                Button(copiedToken ? "已复制" : "复制") {
                    NSPasteboard.general.clearContents()
                    copiedToken = NSPasteboard.general.setString(rawToken, forType: .string)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(PanelStyle.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(PanelStyle.tint.opacity(0.3), lineWidth: 1))
    }

    private var createTokenSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("新建客户端令牌（默认 30 天 · 只读）")
                .font(.system(size: 13, weight: .semibold))
            HStack(spacing: 8) {
                TextField("客户端名称（如 Codex / Claude Code）", text: $newClientName)
                    .textFieldStyle(.roundedBorder)
                Button("生成令牌") {
                    errorMessage = nil
                    copiedToken = false
                    do {
                        let created = try connectionStore.createConnection(clientName: newClientName)
                        revealedToken = (created.record.clientName, created.rawToken)
                        newClientName = ""
                        reloadConnections()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newClientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
    }

    private var connectionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已签发连接")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(connections.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if connections.isEmpty {
                Text("尚未创建任何 MCP 客户端令牌。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(connections) { record in
                    let status = record.status(at: Date())
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(record.clientName).fontWeight(.medium)
                            Text(record.scope.title)
                                .font(.caption2)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                            Text(status.title)
                                .font(.caption2)
                                .foregroundStyle(status == .active ? PanelStyle.tint : .secondary)
                            Spacer()
                            if status != .revoked {
                                Button("轮换") {
                                    errorMessage = nil
                                    copiedToken = false
                                    do {
                                        let rotated = try connectionStore.rotateConnection(id: record.id)
                                        revealedToken = (rotated.record.clientName, rotated.rawToken)
                                        reloadConnections()
                                    } catch {
                                        errorMessage = error.localizedDescription
                                    }
                                }
                                .buttonStyle(.link)
                                Button("撤销", role: .destructive) {
                                    errorMessage = nil
                                    do {
                                        _ = try connectionStore.revokeConnection(id: record.id)
                                        reloadConnections()
                                    } catch {
                                        errorMessage = error.localizedDescription
                                    }
                                }
                                .buttonStyle(.link)
                                .foregroundStyle(PanelStyle.low)
                            }
                        }
                        HStack(spacing: 10) {
                            Text("前缀 \(record.tokenPrefix)…")
                            Text("到期 \(record.expiresAt.formatted(date: .abbreviated, time: .omitted))")
                            if let lastUsed = record.lastUsedAt {
                                Text("最近使用 \(lastUsed.formatted(date: .omitted, time: .shortened))")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    if record.id != connections.last?.id { Divider() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
    }

    private var clientTemplatesSection: some View {
        let tokenValue = revealedToken?.rawToken ?? "<替换为刚生成的 tb_mcp_ 令牌>"
        let snippet = selectedTemplate.snippet(binaryPath: executablePath, tokenPlaceholder: tokenValue)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("客户端接入模板")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(copiedTemplate ? "已复制" : "复制配置") {
                    NSPasteboard.general.clearContents()
                    copiedTemplate = NSPasteboard.general.setString(snippet, forType: .string)
                }
                .buttonStyle(.link)
            }
            Picker("客户端", selection: $selectedTemplate) {
                ForEach(TokenBarMCPClientTemplate.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(snippet)
                .font(.system(size: 10.5, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
    }

    private var unsupportedWebNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text("网页端限制说明：ChatGPT 网页版与 Grok 网页版目前不支持直连本机 stdio MCP 服务，请通过 Codex、Claude Code、Antigravity 或 Gemini CLI 接入。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
    }

    private var selfTestSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("一键自检（纯合成双源数据）")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("运行自检") {
                    selfTestReport = TokenBarMCPServer.runSelfTest(now: Date())
                }
                .buttonStyle(.bordered)
            }
            if let report = selfTestReport {
                ForEach(report.checks) { check in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: check.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(check.passed ? PanelStyle.tint : PanelStyle.low)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.name).fontWeight(.medium)
                            Text(check.detail).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface()
    }

    private func reloadConnections() {
        connections = connectionStore.allConnections()
    }
}
