import CryptoKit
import Foundation
import Security

enum TokenBarMCPScope: String, Codable, Equatable, Sendable {
    case readOnly = "read_only"

    var title: String { "只读" }
}

enum TokenBarMCPConnectionStatus: String, Codable, Equatable, Sendable {
    case active
    case expired
    case revoked

    var title: String {
        switch self {
        case .active: return "有效"
        case .expired: return "已过期"
        case .revoked: return "已撤销"
        }
    }
}

struct TokenBarMCPConnectionRecord: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var clientName: String
    var tokenPrefix: String
    var tokenHash: String
    var scope: TokenBarMCPScope
    var createdAt: Date
    var expiresAt: Date
    var rotatedAt: Date?
    var revokedAt: Date?
    var lastUsedAt: Date?

    func status(at now: Date) -> TokenBarMCPConnectionStatus {
        if revokedAt != nil { return .revoked }
        if now >= expiresAt { return .expired }
        return .active
    }

    func isActive(at now: Date) -> Bool {
        status(at: now) == .active
    }
}

enum TokenBarMCPAuthDecision: Equatable, Sendable {
    case authorized(TokenBarMCPConnectionRecord)
    case missingToken
    case invalidToken
    case expired(UUID)
    case revoked(UUID)

    var isAuthorized: Bool {
        if case .authorized = self { return true }
        return false
    }

    var errorCode: String {
        switch self {
        case .authorized: return "ok"
        case .missingToken: return "missing_token"
        case .invalidToken: return "invalid_token"
        case .expired: return "expired_token"
        case .revoked: return "revoked_token"
        }
    }

    var errorMessage: String {
        switch self {
        case .authorized: return "已授权"
        case .missingToken: return "未提供 MCP 访问令牌（请配置 TOKENBAR_MCP_TOKEN 或在请求中携带令牌）。"
        case .invalidToken: return "MCP 访问令牌无效。"
        case .expired: return "MCP 访问令牌已过期，请在 TokenBar 设置中轮换或重新生成。"
        case .revoked: return "MCP 访问令牌已撤销。"
        }
    }
}

enum TokenBarMCPConnectionError: Error, LocalizedError, Equatable {
    case emptyClientName
    case connectionNotFound
    case connectionRevoked
    case storageUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyClientName: return "请输入客户端名称。"
        case .connectionNotFound: return "未找到对应的 MCP 连接。"
        case .connectionRevoked: return "已撤销的连接不能轮换，请新建连接。"
        case .storageUnavailable: return "无法写入本机 MCP 连接配置。"
        }
    }
}

/// Zero-secret pointer written by GodWorkspace so headless stdio MCP processes
/// read the same active local/cloud profile directory as the menu bar app.
struct TokenBarMCPActiveProfile: Codable, Equatable, Sendable {
    static let fileName = "mcp-active-profile.json"
    var activeDirectoryPath: String
    var isCloudProfile: Bool
    var updatedAt: Date

    static func save(activeDirectory: URL, isCloudProfile: Bool, in baseDirectory: URL, now: Date = Date()) {
        let payload = TokenBarMCPActiveProfile(
            activeDirectoryPath: activeDirectory.standardizedFileURL.path,
            isCloudProfile: isCloudProfile,
            updatedAt: now
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload) else { return }
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let target = baseDirectory.appendingPathComponent(fileName)
        try? data.write(to: target, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    static func resolveDirectory(baseDirectory: URL) -> URL {
        let pointer = baseDirectory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: pointer) else { return baseDirectory }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let profile = try? decoder.decode(TokenBarMCPActiveProfile.self, from: data),
              !profile.activeDirectoryPath.isEmpty else {
            return baseDirectory
        }
        let resolved = URL(fileURLWithPath: profile.activeDirectoryPath).standardizedFileURL
        let basePath = baseDirectory.standardizedFileURL.path
        // Only allow baseDirectory itself or a profile subdirectory under baseDirectory.
        guard resolved.path == basePath || resolved.path.hasPrefix(basePath + "/") else {
            return baseDirectory
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
            return baseDirectory
        }
        return resolved
    }
}

final class TokenBarMCPConnectionStore {
    static let fileName = "mcp-connections.json"
    static let tokenPrefix = "tb_mcp_"
    static let defaultTTL: TimeInterval = 30 * 86_400

    private struct StorageEnvelope: Codable {
        var schemaVersion: Int = 1
        var connections: [TokenBarMCPConnectionRecord]
    }

    let directory: URL
    private let fileURL: URL
    private let lock = NSLock()
    private var records: [TokenBarMCPConnectionRecord] = []

    init(directory: URL) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(Self.fileName)
        reload()
    }

    static func defaultBaseDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBar")
    }

    static func hashToken(_ rawToken: String) -> String {
        let digest = SHA256.hash(data: Data(rawToken.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func generateRawToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return tokenPrefix + hex
    }

    func reload() {
        lock.lock()
        defer { lock.unlock() }
        records = loadFromDisk()
    }

    func allConnections() -> [TokenBarMCPConnectionRecord] {
        lock.lock()
        defer { lock.unlock() }
        records = loadFromDisk()
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    func activeConnections(at now: Date = Date()) -> [TokenBarMCPConnectionRecord] {
        allConnections().filter { $0.isActive(at: now) }
    }

    @discardableResult
    func createConnection(
        clientName: String,
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) throws -> (record: TokenBarMCPConnectionRecord, rawToken: String) {
        let trimmed = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TokenBarMCPConnectionError.emptyClientName }

        let rawToken = Self.generateRawToken()
        let record = TokenBarMCPConnectionRecord(
            id: UUID(),
            clientName: String(trimmed.prefix(80)),
            tokenPrefix: String(rawToken.prefix(13)),
            tokenHash: Self.hashToken(rawToken),
            scope: .readOnly,
            createdAt: now,
            expiresAt: now.addingTimeInterval(max(60, ttl)),
            rotatedAt: nil,
            revokedAt: nil,
            lastUsedAt: nil
        )

        lock.lock()
        defer { lock.unlock() }
        records = loadFromDisk()
        records.append(record)
        try persistLocked()
        return (record, rawToken)
    }

    @discardableResult
    func rotateConnection(
        id: UUID,
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) throws -> (record: TokenBarMCPConnectionRecord, rawToken: String) {
        lock.lock()
        defer { lock.unlock() }
        records = loadFromDisk()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw TokenBarMCPConnectionError.connectionNotFound
        }
        guard records[index].revokedAt == nil else {
            throw TokenBarMCPConnectionError.connectionRevoked
        }
        let rawToken = Self.generateRawToken()
        records[index].tokenPrefix = String(rawToken.prefix(13))
        records[index].tokenHash = Self.hashToken(rawToken)
        records[index].rotatedAt = now
        records[index].expiresAt = now.addingTimeInterval(max(60, ttl))
        try persistLocked()
        return (records[index], rawToken)
    }

    @discardableResult
    func revokeConnection(id: UUID, now: Date = Date()) throws -> TokenBarMCPConnectionRecord {
        lock.lock()
        defer { lock.unlock() }
        records = loadFromDisk()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw TokenBarMCPConnectionError.connectionNotFound
        }
        if records[index].revokedAt == nil {
            records[index].revokedAt = now
            try persistLocked()
        }
        return records[index]
    }

    func authenticate(rawToken: String?, now: Date = Date()) -> TokenBarMCPAuthDecision {
        guard let candidate = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines), !candidate.isEmpty else {
            return .missingToken
        }
        guard candidate.hasPrefix(Self.tokenPrefix) else {
            return .invalidToken
        }
        let hashed = Self.hashToken(candidate)

        lock.lock()
        defer { lock.unlock() }
        records = loadFromDisk()
        guard let index = records.firstIndex(where: { constantTimeEqual($0.tokenHash, hashed) }) else {
            return .invalidToken
        }
        let record = records[index]
        if record.revokedAt != nil {
            return .revoked(record.id)
        }
        if now >= record.expiresAt {
            return .expired(record.id)
        }
        records[index].lastUsedAt = now
        try? persistLocked()
        return .authorized(records[index])
    }

    private func loadFromDisk() -> [TokenBarMCPConnectionRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return records }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let envelope = try? decoder.decode(StorageEnvelope.self, from: data) {
            return envelope.connections
        }
        return []
    }

    private func persistLocked() throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(StorageEnvelope(schemaVersion: 1, connections: records))
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            throw TokenBarMCPConnectionError.storageUnavailable
        }
    }

    private func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
