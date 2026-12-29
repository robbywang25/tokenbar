import Foundation

struct TokenBarMCPSelfTestCheck: Equatable, Identifiable, Sendable {
    var id: String { name }
    var name: String
    var passed: Bool
    var detail: String
}

struct TokenBarMCPSelfTestReport: Equatable, Sendable {
    var checkedAt: Date
    var checks: [TokenBarMCPSelfTestCheck]
    var allPassed: Bool { checks.allSatisfy(\.passed) }
}

final class TokenBarMCPServer {
    static let serverName = "tokenbar-mcp"
    static let serverVersion = "1.0.0"
    static let protocolVersion = "2024-11-05"

    private let connectionStore: TokenBarMCPConnectionStore
    private let provider: any TokenBarMCPDataProvider
    private let defaultToken: String?

    init(
        connectionStore: TokenBarMCPConnectionStore,
        provider: any TokenBarMCPDataProvider,
        defaultToken: String? = ProcessInfo.processInfo.environment["TOKENBAR_MCP_TOKEN"]
    ) {
        self.connectionStore = connectionStore
        self.provider = provider
        self.defaultToken = defaultToken
    }

    /// Runs a headless JSON-RPC 2.0 stdio loop until stdin closes.
    func runStdio() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let response = handleLine(trimmed) {
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
                fflush(stdout)
            }
        }
    }

    func handleLine(_ line: String, now: Date = Date()) -> String? {
        guard let data = line.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return encodeJSON(errorResponse(id: nil, code: -32700, message: "Parse error"))
        }

        let id = raw["id"]
        guard let method = raw["method"] as? String else {
            return encodeJSON(errorResponse(id: id, code: -32600, message: "Invalid Request"))
        }
        let params = raw["params"] as? [String: Any] ?? [:]

        if method == "notifications/initialized" || method.hasPrefix("notifications/") {
            return nil
        }

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": Self.serverName,
                    "version": Self.serverVersion
                ],
                "instructions": "TokenBar 只读额度 MCP 服务。仅返回脱敏额度快照、来源新鲜度与历史趋势，不暴露任何认证令牌、Cookie、邮箱或本机路径。"
            ]
            return encodeJSON(successResponse(id: id, result: result))

        case "ping":
            return encodeJSON(successResponse(id: id, result: [:]))

        case "tools/list":
            let token = extractToken(from: params)
            let decision = connectionStore.authenticate(rawToken: token, now: now)
            guard decision.isAuthorized else {
                return encodeJSON(errorResponse(
                    id: id,
                    code: -32001,
                    message: "Unauthorized (\(decision.errorCode)): \(decision.errorMessage)",
                    data: ["errorCode": decision.errorCode]
                ))
            }
            return encodeJSON(successResponse(id: id, result: ["tools": toolDefinitions()]))

        case "tools/call":
            let token = extractToken(from: params)
            let decision = connectionStore.authenticate(rawToken: token, now: now)
            guard decision.isAuthorized else {
                return encodeJSON(errorResponse(
                    id: id,
                    code: -32001,
                    message: "Unauthorized (\(decision.errorCode)): \(decision.errorMessage)",
                    data: ["errorCode": decision.errorCode]
                ))
            }
            guard let toolName = params["name"] as? String else {
                return encodeJSON(errorResponse(id: id, code: -32602, message: "Missing tool name"))
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            return encodeJSON(callTool(id: id, name: toolName, arguments: arguments, now: now))

        default:
            return encodeJSON(errorResponse(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    private func extractToken(from params: [String: Any]) -> String? {
        if let meta = params["_meta"] as? [String: Any], let token = meta["token"] as? String, !token.isEmpty {
            return token
        }
        if let token = params["authToken"] as? String, !token.isEmpty {
            return token
        }
        return defaultToken
    }

    private func callTool(id: Any?, name: String, arguments: [String: Any], now: Date) -> [String: Any] {
        switch name {
        case "tokenbar_get_status":
            let dto = provider.status(at: now)
            return toolPayloadResponse(id: id, encodable: dto)

        case "tokenbar_list_quotas":
            let providerFilter = arguments["provider"] as? String
            let freshnessFilter = arguments["freshness"] as? String
            let includeDisabled = arguments["includeDisabled"] as? Bool ?? false
            let items = provider.listQuotas(
                providerFilter: providerFilter,
                freshnessFilter: freshnessFilter,
                includeDisabled: includeDisabled,
                at: now
            )
            struct ListEnvelope: Codable {
                var checkedAt: Date
                var count: Int
                var accounts: [TokenBarMCPAccountQuotaDTO]
            }
            return toolPayloadResponse(id: id, encodable: ListEnvelope(checkedAt: now, count: items.count, accounts: items))

        case "tokenbar_get_account_quota":
            guard let accountID = arguments["accountId"] as? String, !accountID.isEmpty else {
                return errorResponse(id: id, code: -32602, message: "Missing required argument: accountId")
            }
            guard let account = provider.accountQuota(accountID: accountID, at: now) else {
                return toolErrorResponse(id: id, message: "未找到对应账号：\(accountID)")
            }
            return toolPayloadResponse(id: id, encodable: account)

        case "tokenbar_get_quota_history":
            guard let accountID = arguments["accountId"] as? String, !accountID.isEmpty else {
                return errorResponse(id: id, code: -32602, message: "Missing required argument: accountId")
            }
            let windowID = arguments["windowId"] as? String
            let rawRange = (arguments["range"] as? String) ?? QuotaHistoryRange.hour.rawValue
            guard let range = QuotaHistoryRange(rawValue: rawRange) else {
                return errorResponse(id: id, code: -32602, message: "Invalid range: \(rawRange). Expected 1h, 24h, or 7d.")
            }
            let series = provider.quotaHistory(accountID: accountID, windowID: windowID, range: range, at: now)
            struct HistoryEnvelope: Codable {
                var accountID: String
                var range: String
                var seriesCount: Int
                var series: [TokenBarMCPHistorySeriesDTO]
            }
            return toolPayloadResponse(
                id: id,
                encodable: HistoryEnvelope(accountID: accountID, range: range.rawValue, seriesCount: series.count, series: series)
            )

        case "tokenbar_list_sources":
            let sources = provider.listSources(at: now)
            struct SourcesEnvelope: Codable {
                var checkedAt: Date
                var count: Int
                var sources: [TokenBarMCPSourceDTO]
            }
            return toolPayloadResponse(id: id, encodable: SourcesEnvelope(checkedAt: now, count: sources.count, sources: sources))

        default:
            return errorResponse(id: id, code: -32601, message: "Unknown or disallowed tool: \(name)")
        }
    }

    private func toolPayloadResponse<T: Encodable>(id: Any?, encodable: T) -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(encodable),
              let text = String(data: data, encoding: .utf8) else {
            return errorResponse(id: id, code: -32603, message: "Failed to encode tool response")
        }
        // Runtime privacy guard: refuse to emit any payload containing sensitive markers.
        let violations = TokenBarMCPSanitizer.detectSensitiveLeakage(in: text)
        if !violations.isEmpty {
            return errorResponse(
                id: id,
                code: -32002,
                message: "Sanitization guard blocked response",
                data: ["violations": violations]
            )
        }
        let structured = (try? JSONSerialization.jsonObject(with: data)) ?? [:]
        return successResponse(id: id, result: [
            "content": [
                ["type": "text", "text": text]
            ],
            "structuredContent": structured,
            "isError": false
        ])
    }

    private func toolErrorResponse(id: Any?, message: String) -> [String: Any] {
        successResponse(id: id, result: [
            "content": [
                ["type": "text", "text": message]
            ],
            "isError": true
        ])
    }

    private func toolDefinitions() -> [[String: Any]] {
        let annotations: [String: Any] = [
            "readOnlyHint": true,
            "destructiveHint": false,
            "idempotentHint": true,
            "openWorldHint": false
        ]
        return [
            [
                "name": "tokenbar_get_status",
                "description": "获取 TokenBar 只读运行状态、账号新鲜度汇总与来源数量（不含任何凭据）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:],
                    "additionalProperties": false
                ],
                "annotations": annotations
            ],
            [
                "name": "tokenbar_list_quotas",
                "description": "列出脱敏后的各账号额度快照、来源与更新时间、新鲜度状态（fresh/stale）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "provider": ["type": "string", "description": "按服务商筛选（如 codex、claude、grok）"],
                        "freshness": ["type": "string", "enum": ["fresh", "stale"], "description": "按新鲜度筛选"],
                        "includeDisabled": ["type": "boolean", "description": "是否包含已关闭账号，默认 false"]
                    ],
                    "additionalProperties": false
                ],
                "annotations": annotations
            ],
            [
                "name": "tokenbar_get_account_quota",
                "description": "按 accountId 获取单个账号的脱敏额度窗口、重置时间与状态详情。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "accountId": ["type": "string", "description": "账号 UUID"]
                    ],
                    "required": ["accountId"],
                    "additionalProperties": false
                ],
                "annotations": annotations
            ],
            [
                "name": "tokenbar_get_quota_history",
                "description": "获取指定账号的本机/来源额度历史趋势点（1h / 24h / 7d）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "accountId": ["type": "string", "description": "账号 UUID"],
                        "windowId": ["type": "string", "description": "可选窗口 ID"],
                        "range": ["type": "string", "enum": ["1h", "24h", "7d"], "description": "时间范围，默认 1h"]
                    ],
                    "required": ["accountId"],
                    "additionalProperties": false
                ],
                "annotations": annotations
            ],
            [
                "name": "tokenbar_list_sources",
                "description": "列出已配置数据来源的健康状态、新鲜/陈旧计数与失败原因（不含路径、SSH 主机或凭据）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:],
                    "additionalProperties": false
                ],
                "annotations": annotations
            ]
        ]
    }

    private func successResponse(id: Any?, result: [String: Any]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "result": result
        ]
    }

    private func errorResponse(id: Any?, code: Int, message: String, data: [String: Any]? = nil) -> [String: Any] {
        var error: [String: Any] = ["code": code, "message": message]
        if let data { error["data"] = data }
        return [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": error
        ]
    }

    private func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Serialization error"}}"#
        }
        return text
    }

    /// Runs an isolated synthetic self-test without touching user credentials or production files.
    static func runSelfTest(now: Date = Date()) -> TokenBarMCPSelfTestReport {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-mcp-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var checks: [TokenBarMCPSelfTestCheck] = []
        let store = TokenBarMCPConnectionStore(directory: tempDir)
        let provider = SyntheticTokenBarMCPDataProvider()

        guard let created = try? store.createConnection(clientName: "SelfTest", now: now) else {
            return TokenBarMCPSelfTestReport(
                checkedAt: now,
                checks: [TokenBarMCPSelfTestCheck(name: "令牌创建", passed: false, detail: "无法在临时目录创建合成令牌")]
            )
        }

        let server = TokenBarMCPServer(connectionStore: store, provider: provider, defaultToken: created.rawToken)

        // 1. initialize
        let initResp = server.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#, now: now) ?? ""
        checks.append(TokenBarMCPSelfTestCheck(
            name: "MCP 握手 (initialize)",
            passed: initResp.contains(serverName) && initResp.contains(serverVersion),
            detail: initResp.contains(serverName) ? "返回 tokenbar-mcp \(serverVersion)" : "握手响应异常"
        ))

        // 2. tools/list
        let listResp = server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#, now: now) ?? ""
        let expectedTools = ["tokenbar_get_status", "tokenbar_list_quotas", "tokenbar_get_account_quota", "tokenbar_get_quota_history", "tokenbar_list_sources"]
        let allToolsPresent = expectedTools.allSatisfy { listResp.contains($0) }
        checks.append(TokenBarMCPSelfTestCheck(
            name: "只读工具列表 (5 tools)",
            passed: allToolsPresent,
            detail: allToolsPresent ? "5 个只读工具全部就绪" : "缺少预期只读工具"
        ))

        // 3. fresh vs stale differentiation
        let quotasResp = server.handleLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"tokenbar_list_quotas","arguments":{}}}"#, now: now) ?? ""
        let hasFreshAndStale = quotasResp.contains("Codex Pro")
            && quotasResp.contains("Claude Max")
            && quotasResp.contains("\"freshness\":\"fresh\"")
            && quotasResp.contains("\"freshness\":\"stale\"")
        checks.append(TokenBarMCPSelfTestCheck(
            name: "双源新鲜度区分 (fresh vs stale)",
            passed: hasFreshAndStale,
            detail: hasFreshAndStale ? "Codex Pro=fresh，Claude Max=stale" : "未能准确区分正常源与陈旧源"
        ))

        // 4. zero leakage check
        let violations = TokenBarMCPSanitizer.detectSensitiveLeakage(in: quotasResp)
        checks.append(TokenBarMCPSelfTestCheck(
            name: "零凭据/路径/邮箱/Reserve 泄露",
            passed: violations.isEmpty,
            detail: violations.isEmpty ? "脱敏断言通过" : "发现泄露项：\(violations.joined(separator: ", "))"
        ))

        // 5. revoked rejection
        _ = try? store.revokeConnection(id: created.record.id, now: now)
        let revokedResp = server.handleLine(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"tokenbar_get_status","arguments":{}}}"#, now: now) ?? ""
        let rejectedAfterRevoke = revokedResp.contains("revoked_token") && revokedResp.contains("-32001")
        checks.append(TokenBarMCPSelfTestCheck(
            name: "撤销令牌立即拒绝",
            passed: rejectedAfterRevoke,
            detail: rejectedAfterRevoke ? "撤销后返回 -32001 revoked_token" : "撤销后未拦截"
        ))

        return TokenBarMCPSelfTestReport(checkedAt: now, checks: checks)
    }

    static func runCLI(arguments: [String]) -> Int32 {
        var token = ProcessInfo.processInfo.environment["TOKENBAR_MCP_TOKEN"]
        var useSynthetic = false
        var baseDir = TokenBarMCPConnectionStore.defaultBaseDirectory()

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--token":
                if index + 1 < arguments.count {
                    token = arguments[index + 1]
                    index += 1
                }
            case "--synthetic":
                useSynthetic = true
            case "--profile-dir":
                if index + 1 < arguments.count {
                    baseDir = URL(fileURLWithPath: arguments[index + 1])
                    index += 1
                }
            default:
                break
            }
            index += 1
        }

        let store = TokenBarMCPConnectionStore(directory: baseDir)
        let provider: any TokenBarMCPDataProvider = useSynthetic
            ? SyntheticTokenBarMCPDataProvider()
            : LivePersistenceMCPDataProvider(baseDirectory: baseDir)
        let server = TokenBarMCPServer(connectionStore: store, provider: provider, defaultToken: token)
        server.runStdio()
        return 0
    }
}
