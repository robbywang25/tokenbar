import Foundation
import CoreFoundation
import CryptoKit
import Darwin

enum CredentialWriteError: Error {
    case changed(Data)
}

/// A bounded, no-follow snapshot includes the version checked immediately before rename.
struct CredentialFileSnapshot {
    let data: Data
    let info: stat
    let acl: Data

    static func read(_ path: String) throws -> CredentialFileSnapshot {
        guard path.utf8.count <= 4_096, path.rangeOfCharacter(from: .controlCharacters) == nil else { throw ProviderError.invalidConfiguration }
        let descriptor = open(NSString(string: path).expandingTildeInPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw errno == ELOOP ? ProviderError.awaitingClientRefresh : ProviderError.needsAuth }
        defer { close(descriptor) }
        return try read(descriptor)
    }

    static func read(_ descriptor: Int32) throws -> CredentialFileSnapshot {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= ProviderClient.maximumBytes,
              lseek(descriptor, 0, SEEK_SET) == 0 else { throw ProviderError.awaitingClientRefresh }
        let data = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).read(upToCount: ProviderClient.maximumBytes + 1) ?? Data()
        guard data.count <= ProviderClient.maximumBytes else { throw ProviderError.invalidData }
        var after = stat()
        guard fstat(descriptor, &after) == 0, sameVersion(info, after) else { throw ProviderError.awaitingClientRefresh }
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT else { throw ProviderError.awaitingClientRefresh }
            return CredentialFileSnapshot(data: data, info: after, acl: Data())
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var length = 0
        guard let text = acl_to_text(acl, &length), length >= 0, length <= ProviderClient.maximumBytes else { throw ProviderError.awaitingClientRefresh }
        defer { acl_free(text) }
        return CredentialFileSnapshot(data: data, info: after, acl: Data(bytes: text, count: length))
    }

    func matches(_ other: CredentialFileSnapshot) -> Bool {
        Self.sameVersion(info, other.info) && data == other.data && sameMetadata(other)
    }

    func sameMetadata(_ other: CredentialFileSnapshot) -> Bool {
        info.st_uid == other.info.st_uid && info.st_gid == other.info.st_gid &&
            info.st_mode & 0o7777 == other.info.st_mode & 0o7777 && acl == other.acl
    }

    private static func sameVersion(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev && first.st_ino == second.st_ino && first.st_size == second.st_size &&
            first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec &&
            first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }
}

/// Preflight uses this same replacement with identical bytes, proving rename and metadata preservation.
enum CredentialFileReplacement {
    @discardableResult
    static func replace(_ data: Data, at path: String, original: CredentialFileSnapshot,
                        beforeReplace: (() throws -> Void)? = nil) throws -> CredentialFileSnapshot {
        guard data.count <= ProviderClient.maximumBytes else { throw ProviderError.invalidData }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        let directory = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ProviderError.awaitingClientRefresh }
        defer { close(directory) }
        var directoryInfo = stat()
        guard fstat(directory, &directoryInfo) == 0, directoryInfo.st_mode & 0o222 != 0,
              access(parent, W_OK | X_OK) == 0, original.info.st_uid == getuid(),
              original.info.st_mode & S_IWUSR != 0 else { throw ProviderError.awaitingClientRefresh }
        let source = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard source >= 0 else { throw ProviderError.awaitingClientRefresh }
        defer { close(source) }
        let current = try CredentialFileSnapshot.read(source)
        guard current.matches(original) else { throw CredentialWriteError.changed(current.data) }
        let name = ".tokenbar-oauth-" + UUID().uuidString
        let temporary = openat(directory, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard temporary >= 0 else { throw ProviderError.awaitingClientRefresh }
        defer { close(temporary); unlinkat(directory, name, 0) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(temporary, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw ProviderError.awaitingClientRefresh }
                offset += count
            }
        }
        guard fcopyfile(source, temporary, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_ACL | COPYFILE_XATTR)) == 0,
              fsync(temporary) == 0 else { throw ProviderError.awaitingClientRefresh }
        let prepared = try CredentialFileSnapshot.read(temporary)
        guard prepared.data == data, prepared.sameMetadata(original) else { throw ProviderError.awaitingClientRefresh }
        try beforeReplace?()
        let latestDescriptor = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard latestDescriptor >= 0 else { throw ProviderError.awaitingClientRefresh }
        defer { close(latestDescriptor) }
        let latest = try CredentialFileSnapshot.read(latestDescriptor)
        guard latest.matches(original) else { throw CredentialWriteError.changed(latest.data) }
        // The official client has no shared compare-and-swap: it can still write
        // between this final inode/mtime/bytes check and rename. Recovery retains our grant.
        guard renameat(directory, name, directory, url.lastPathComponent) == 0 else { throw ProviderError.awaitingClientRefresh }
        let installedDescriptor = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard installedDescriptor >= 0 else { throw ProviderError.awaitingClientRefresh }
        defer { close(installedDescriptor) }
        let installed = try CredentialFileSnapshot.read(installedDescriptor)
        guard installed.info.st_ino == prepared.info.st_ino, installed.info.st_dev == prepared.info.st_dev,
              installed.data == data, installed.sameMetadata(original), fsync(directory) == 0 else { throw ProviderError.awaitingClientRefresh }
        return installed
    }
}

/// The prepared record also prevents a second exchange after an interrupted first one.
private struct OAuthRecoveryRecord: Codable {
    let provider: ProviderKind
    let filePath: String?
    let service: String?
    let account: String?
    let previousRefresh: String
    var credentialBlob: Data
    var response: Data?
    let issuedAt: Date

    var location: CredentialLocation {
        if let filePath { return .file(filePath) }
        return .keychain(service: service ?? "", account: account)
    }

    init(provider: ProviderKind, location: CredentialLocation, previousRefresh: String, credentialBlob: Data, issuedAt: Date) {
        self.provider = provider; self.previousRefresh = previousRefresh
        self.credentialBlob = credentialBlob; self.issuedAt = issuedAt
        switch location {
        case .file: filePath = location.identityLocation; service = nil; account = nil
        case .keychain(let name, let item): filePath = nil; service = name; account = item
        }
    }
}

actor OAuthCredentialCoordinator {
    static let shared = OAuthCredentialCoordinator()
    static let recoveryService = "wang.robby.tokenbar.oauth-recovery"
    static let maximumRecoveryBytes = 4 * ProviderClient.maximumBytes
    private struct Flight {
        let id: UUID
        let forced: Bool
        let rejectedToken: String?
        let task: Task<[String: Any], Error>
    }
    private var flights: [String: Flight] = [:]
    private var locationWrites: [String: (UUID, Task<Void, Never>)] = [:]
    private var pending: [String: OAuthRecoveryRecord] = [:]

    static func recoveryAccount(kind: ProviderKind, location: CredentialLocation) -> String {
        SHA256.hash(data: Data(location.identityLocation.utf8)).hexString + ":" + kind.rawValue
    }

    @discardableResult
    func removeRecovery(kind: ProviderKind, location: CredentialLocation, keychain: any CredentialKeychain) async -> Bool {
        guard [.claude, .codex].contains(kind) else { return false }
        let key = Self.recoveryAccount(kind: kind, location: location)
        let writeKey = location.identityLocation
        let predecessor = locationWrites[writeKey]?.1
        let id = UUID()
        let cleanup = Task {
            await predecessor?.value
            do {
                try self.clear(key, keychain: keychain)
                return true
            } catch {
                return false
            }
        }
        locationWrites[writeKey] = (id, Task { _ = await cleanup.value })
        let removed = await cleanup.value
        if locationWrites[writeKey]?.0 == id { locationWrites[writeKey] = nil }
        return removed
    }

    func credential(kind: ProviderKind, location: CredentialLocation, forceRefresh: Bool = false,
                    rejectedToken: String? = nil, now: Date,
                    read: @escaping @Sendable () throws -> Data, keychain: any CredentialKeychain,
                    http: @escaping @Sendable (URLRequest) async throws -> Data) async throws -> [String: Any] {
        guard [.claude, .codex].contains(kind) else { throw ProviderError.invalidConfiguration }
        let key = Self.recoveryAccount(kind: kind, location: location)
        if let flight = flights[key] {
            let value = try await flight.task.value
            if flights[key]?.id == flight.id { flights[key] = nil }
            // A 401 arriving during a plain read must still evaluate its own rejected token.
            if !forceRefresh || (flight.forced && flight.rejectedToken == rejectedToken) ||
                (rejectedToken != nil && Self.access(value, kind: kind) != rejectedToken) { return value }
        }
        return try await enqueue(kind: kind, location: location, forceRefresh: forceRefresh,
                                 rejectedToken: rejectedToken, now: now, read: read, keychain: keychain, http: http)
    }

    /// Startup only retries saved write-backs; it never contacts a token endpoint.
    func recoverPending(keychain: any CredentialKeychain, eligibleRecoveryAccounts: Set<String>) async {
        guard let records = try? keychain.recoveryRecords(), records.count <= 1_000 else { return }
        for (key, data) in records {
            guard eligibleRecoveryAccounts.contains(key), data.count <= Self.maximumRecoveryBytes,
                  let record = try? JSONDecoder().decode(OAuthRecoveryRecord.self, from: data),
                  Self.valid(record), Self.recoveryAccount(kind: record.provider, location: record.location) == key else { continue }
            if pending[key] == nil { pending[key] = record }
            _ = try? await enqueue(kind: record.provider, location: record.location, forceRefresh: false, rejectedToken: nil,
                                  now: Date(), read: { try keychain.read(service: record.service ?? "", account: record.account) },
                                  keychain: keychain, recoveryOnly: true, http: { _ in throw ProviderError.awaitingClientRefresh })
        }
    }

    private func enqueue(kind: ProviderKind, location: CredentialLocation, forceRefresh: Bool, rejectedToken: String?, now: Date,
                         read: @escaping @Sendable () throws -> Data, keychain: any CredentialKeychain,
                         recoveryOnly: Bool = false, http: @escaping @Sendable (URLRequest) async throws -> Data) async throws -> [String: Any] {
        let key = Self.recoveryAccount(kind: kind, location: location)
        let writeKey = location.identityLocation
        let predecessor = locationWrites[writeKey]?.1
        let id = UUID()
        let task = Task {
            await predecessor?.value
            // Each provider re-reads its own section after a peer's write at this location.
            return try await self.load(kind: kind, location: location, forceRefresh: forceRefresh, rejectedToken: rejectedToken,
                                       now: now, read: read, keychain: keychain, recoveryOnly: recoveryOnly, http: http)
        }
        flights[key] = Flight(id: id, forced: forceRefresh, rejectedToken: rejectedToken, task: task)
        locationWrites[writeKey] = (id, Task { _ = try? await task.value })
        defer {
            if flights[key]?.id == id { flights[key] = nil }
            if locationWrites[writeKey]?.0 == id { locationWrites[writeKey] = nil }
        }
        return try await task.value
    }

    private func load(kind: ProviderKind, location: CredentialLocation, forceRefresh: Bool, rejectedToken: String?, now: Date,
                      read: @escaping @Sendable () throws -> Data, keychain: any CredentialKeychain, recoveryOnly: Bool,
                      http: @escaping @Sendable (URLRequest) async throws -> Data) async throws -> [String: Any] {
        let key = Self.recoveryAccount(kind: kind, location: location)
        if pending[key] == nil, let saved = try keychain.readRecovery(account: key) {
            guard saved.count <= Self.maximumRecoveryBytes,
                  let record = try? JSONDecoder().decode(OAuthRecoveryRecord.self, from: saved), Self.valid(record),
                  Self.recoveryAccount(kind: record.provider, location: record.location) == key else { throw ProviderError.awaitingClientRefresh }
            pending[key] = record
        }
        if let record = pending[key] {
            return try recover(record, key: key, read: read, keychain: keychain)
        }
        func readData() throws -> Data { try Self.read(location, read: read) }
        let original = try readData()
        let auth = try Self.object(original)
        let oauth = Self.section(auth, kind: kind)
        guard let token = Self.access(auth, kind: kind) else { throw ProviderError.needsAuth }
        if forceRefresh, let rejectedToken, rejectedToken != token { return auth }
        let expiration = kind == .claude ? Self.claudeExpiration(oauth["expiresAt"]) : Self.jwtExpiration(token)
        guard !recoveryOnly, forceRefresh || expiration.map({ $0 <= now.timeIntervalSince1970 }) == true else { return auth }
        guard let refresh = Self.refresh(auth, kind: kind) else { throw ProviderError.awaitingClientRefresh }

        var filePreflight: CredentialFileSnapshot?
        do {
            switch location {
            case .file(let path):
                let snapshot = try CredentialFileSnapshot.read(path)
                guard snapshot.data == original else { return try Self.object(snapshot.data) }
                filePreflight = try CredentialFileReplacement.replace(original, at: location.identityLocation, original: snapshot)
            case .keychain(let service, let account):
                // update also compares the data again against its persistent-ref selection.
                let latest = try readData()
                guard latest == original else { return try Self.object(latest) }
                try keychain.update(original, replacing: original, service: service, account: account)
            }
        } catch CredentialWriteError.changed(let changed) { return try Self.object(changed) }
        catch { throw ProviderError.awaitingClientRefresh }
        let beforeRequest = try readData()
        guard beforeRequest == original else { return try Self.object(beforeRequest) }
        if let filePreflight {
            let latest = try CredentialFileSnapshot.read(location.identityLocation)
            guard latest.matches(filePreflight) else { return try Self.object(latest.data) }
        }
        var record = OAuthRecoveryRecord(provider: kind, location: location, previousRefresh: refresh, credentialBlob: original, issuedAt: now)
        // Prove our own journal is writable before making a potentially rotating request.
        try save(record, key: key, keychain: keychain)
        var request = URLRequest(url: URL(string: kind == .claude ? "https://console.anthropic.com/v1/oauth/token" : "https://auth.openai.com/oauth/token")!)
        request.httpMethod = "POST"; request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body = ["grant_type": "refresh_token", "refresh_token": refresh,
                    "client_id": kind == .claude ? "9d1c250a-e61b-44d9-88ed-5944d1962f5e" : "app_EMoamEEZ73f0CkXaXp7hrann"]
        if kind == .codex { body["scope"] = "openid profile email" }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let responseData: Data
        do { responseData = try await http(request) }
        catch {
            if error as? ProviderError == .needsAuth || error as? ProviderError == .unauthorized {
                try? clear(key, keychain: keychain)
            }
            // An uncertain exchange keeps its prepared journal: retrying could rotate twice.
            if let changed = try? readData(), let latest = try? Self.object(changed),
               let latestRefresh = Self.refresh(latest, kind: kind), latestRefresh != refresh {
                try? clear(key, keychain: keychain); return latest
            }
            throw error
        }
        record.response = responseData
        if let response = try? Self.object(responseData) {
            if response["error"] as? String == "invalid_grant", Self.secret(response["access_token"]) == nil,
               Self.secret(response["refresh_token"]) == nil {
                try? clear(key, keychain: keychain)
                if let changed = try? readData(), let latest = try? Self.object(changed), Self.refresh(latest, kind: kind) != refresh { return latest }
                throw ProviderError.needsAuth
            }
            record.credentialBlob = (try? Self.merged(response, into: auth, kind: kind, issuedAt: now)) ?? original
        }
        // Retain the complete response in memory even if Keychain becomes unavailable.
        pending[key] = record
        try? save(record, key: key, keychain: keychain)
        return try recover(record, key: key, read: read, keychain: keychain)
    }

    private func recover(_ record: OAuthRecoveryRecord, key: String, read: () throws -> Data,
                         keychain: any CredentialKeychain) throws -> [String: Any] {
        let kind = record.provider
        let recovered = try? Self.usable(record)
        for _ in 0..<3 {
            do {
                let currentData = try Self.read(record.location, read: read)
                let current = try Self.object(currentData)
                let currentRefresh = Self.refresh(current, kind: kind)
                let newRefresh = record.response.flatMap { try? Self.object($0) }.flatMap { Self.secret($0["refresh_token"]) } ?? record.previousRefresh
                if let currentRefresh, currentRefresh != record.previousRefresh && currentRefresh != newRefresh {
                    try? clear(key, keychain: keychain)
                    return current
                }
                try save(record, key: key, keychain: keychain)
                guard let recovered else { throw ProviderError.awaitingClientRefresh }
                guard let response = record.response else { throw ProviderError.awaitingClientRefresh }
                // Never clear the only durable grant until a complete, valid response is installed.
                guard Self.canWriteResponse(try Self.object(response), kind: kind) else { return recovered }
                let updated = try Self.merged(Self.object(response), into: current, kind: kind, issuedAt: record.issuedAt)
                // Never overwrite another login's grant, including a missing/invalid refresh token.
                guard currentRefresh == record.previousRefresh || currentRefresh == newRefresh else { return recovered }
                switch record.location {
                case .file(let path):
                    let snapshot = try CredentialFileSnapshot.read(path)
                    guard snapshot.data == currentData else { continue }
                    try CredentialFileReplacement.replace(updated, at: path, original: snapshot)
                case .keychain(let service, let account):
                    try keychain.update(updated, replacing: currentData, service: service, account: account)
                }
                try clear(key, keychain: keychain)
                return try Self.object(updated)
            } catch CredentialWriteError.changed { continue }
            catch {
                try? save(record, key: key, keychain: keychain)
                if let recovered { return recovered }
                throw ProviderError.awaitingClientRefresh
            }
        }
        if let recovered { return recovered }
        throw ProviderError.awaitingClientRefresh
    }

    private func save(_ record: OAuthRecoveryRecord, key: String, keychain: any CredentialKeychain) throws {
        let data = try JSONEncoder().encode(record)
        guard data.count <= Self.maximumRecoveryBytes else { throw ProviderError.awaitingClientRefresh }
        try keychain.saveRecovery(data, account: key)
        guard try keychain.readRecovery(account: key) == data else { throw ProviderError.awaitingClientRefresh }
        pending[key] = record
    }

    private func clear(_ key: String, keychain: any CredentialKeychain) throws {
        try keychain.deleteRecovery(account: key)
        pending[key] = nil
    }

    private static func valid(_ record: OAuthRecoveryRecord) -> Bool {
        guard [.codex, .claude].contains(record.provider), record.credentialBlob.count <= ProviderClient.maximumBytes,
              (record.response?.count ?? 0) <= ProviderClient.maximumBytes, secret(record.previousRefresh) != nil else { return false }
        if let path = record.filePath {
            return record.service == nil && path.hasPrefix("/") && path.utf8.count <= 4_096 && path.rangeOfCharacter(from: .controlCharacters) == nil
        }
        guard let service = record.service, !service.isEmpty, service.utf8.count <= 1_024,
              service != recoveryService, service.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        return record.account.map { $0.utf8.count <= 1_024 && $0.rangeOfCharacter(from: .controlCharacters) == nil } ?? true
    }

    private static func read(_ location: CredentialLocation, read: () throws -> Data) throws -> Data {
        switch location {
        case .file(let path): return try CredentialFileSnapshot.read(path).data
        case .keychain:
            let data = try read()
            guard data.count <= ProviderClient.maximumBytes else { throw ProviderError.invalidData }
            return data
        }
    }

    private static func usable(_ record: OAuthRecoveryRecord) throws -> [String: Any] {
        guard let responseData = record.response else { throw ProviderError.awaitingClientRefresh }
        let response = try object(responseData)
        guard secret(response["access_token"]) != nil else { throw ProviderError.awaitingClientRefresh }
        return try object(merged(response, into: object(record.credentialBlob), kind: record.provider, issuedAt: record.issuedAt))
    }

    private static func canWriteResponse(_ response: [String: Any], kind: ProviderKind) -> Bool {
        guard response["error"] == nil, secret(response["access_token"]) != nil else { return false }
        for name in ["refresh_token", "id_token"] where response[name] != nil {
            guard secret(response[name]) != nil else { return false }
        }
        if kind == .claude {
            guard let value = response["expires_in"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, value.doubleValue > 0, value.doubleValue <= 366 * 86_400 else { return false }
        }
        return true
    }

    private static func merged(_ response: [String: Any], into auth: [String: Any], kind: ProviderKind, issuedAt: Date) throws -> Data {
        var current = auth
        var updated = section(current, kind: kind)
        if let access = response["access_token"] { updated[kind == .claude ? "accessToken" : "access_token"] = access }
        if let refresh = response["refresh_token"] { updated[kind == .claude ? "refreshToken" : "refresh_token"] = refresh }
        if kind == .claude {
            if let value = response["expires_in"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
               value.doubleValue.isFinite, value.doubleValue > 0, value.doubleValue <= 366 * 86_400 {
                updated["expiresAt"] = (issuedAt.timeIntervalSince1970 + value.doubleValue) * 1_000
            }
            if current["claudeAiOauth"] != nil { current["claudeAiOauth"] = updated } else { current = updated }
        } else {
            if let idToken = response["id_token"] { updated["id_token"] = idToken }
            current["tokens"] = updated
            current["last_refresh"] = ISO8601DateFormatter().string(from: issuedAt)
        }
        let data = try JSONSerialization.data(withJSONObject: current, options: [.sortedKeys])
        guard data.count <= ProviderClient.maximumBytes else { throw ProviderError.invalidData }
        return data
    }

    private static func section(_ auth: [String: Any], kind: ProviderKind) -> [String: Any] {
        kind == .claude ? (auth["claudeAiOauth"] as? [String: Any] ?? auth) : (auth["tokens"] as? [String: Any] ?? [:])
    }
    private static func access(_ auth: [String: Any], kind: ProviderKind) -> String? {
        secret(section(auth, kind: kind)[kind == .claude ? "accessToken" : "access_token"])
    }
    private static func refresh(_ auth: [String: Any], kind: ProviderKind) -> String? {
        secret(section(auth, kind: kind)[kind == .claude ? "refreshToken" : "refresh_token"])
    }
    private static func secret(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= 32_768,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }
    private static func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= ProviderClient.maximumBytes,
              let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ProviderError.invalidData }
        return result
    }
    private static func jwtExpiration(_ token: String) -> Double? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload), let value = try? object(data),
              let number = value["exp"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func claudeExpiration(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue / 1_000
    }
}

extension ProviderClient {
    func recoverOAuthCredentials(accounts: [AccountConfig]) async {
        let eligible = Set(accounts.filter(\.enabled).compactMap { account -> String? in
            guard let connection = try? account.connection else { return nil }
            switch connection {
            case .claude(let location), .codex(let location):
                return OAuthCredentialCoordinator.recoveryAccount(kind: account.provider, location: location)
            default: return nil
            }
        })
        guard !eligible.isEmpty else { return }
        await OAuthCredentialCoordinator.shared.recoverPending(keychain: credentialKeychain, eligibleRecoveryAccounts: eligible)
    }
}
