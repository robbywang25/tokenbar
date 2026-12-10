import Darwin
import Foundation

struct PersistenceFile<Value: Codable> {
    let name: String
    let maximumBytes: Int
    let schemaVersion: Int?
    let validate: (Value) throws -> Void

    init(name: String, maximumBytes: Int = 2_097_152, schemaVersion: Int? = nil,
         validate: @escaping (Value) throws -> Void = { _ in }) {
        self.name = name
        self.maximumBytes = maximumBytes
        self.schemaVersion = schemaVersion
        self.validate = validate
    }
}

enum PersistenceLoad<Value> {
    case missing
    case loaded(Value)
    case unreadable
}

enum PersistenceError: Error {
    case unreadable, invalidFile, tooLarge, unsupportedSchema, unavailable
}

private struct PersistenceEnvelope<Value: Encodable>: Encodable {
    let schemaVersion: Int
    let value: Value
}

extension PersistenceEnvelope: Decodable where Value: Decodable {}

/// Only the durability boundary is injectable; descriptor creation and validation stay in the store.
protocol PersistenceFileOperations {
    func synchronize(_ descriptor: Int32) throws
    func rename(_ temporary: String, to name: String, in directoryFD: Int32) throws
}

struct LocalPersistenceFileOperations: PersistenceFileOperations {
    private let fullSynchronize: (Int32) -> Int32
    private let synchronizeDescriptor: (Int32) -> Int32

    init(fullSynchronize: @escaping (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) },
         synchronizeDescriptor: @escaping (Int32) -> Int32 = { fsync($0) }) {
        self.fullSynchronize = fullSynchronize
        self.synchronizeDescriptor = synchronizeDescriptor
    }

    func synchronize(_ descriptor: Int32) throws {
        // fsync alone may leave data in the device's volatile write cache on macOS.
        while fullSynchronize(descriptor) != 0 {
            switch errno {
            case EINTR: continue
            case ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL, ENOTTY:
                // Some filesystems/descriptors do not support the stronger flush.
                try synchronizeWithFsync(descriptor)
                return
            default: throw PersistenceError.unavailable
            }
        }
    }

    private func synchronizeWithFsync(_ descriptor: Int32) throws {
        while synchronizeDescriptor(descriptor) != 0 {
            if errno == EINTR { continue }
            throw PersistenceError.unavailable
        }
    }

    func rename(_ temporary: String, to name: String, in directoryFD: Int32) throws {
        guard renameat(directoryFD, temporary, directoryFD, name) == 0 else { throw PersistenceError.unavailable }
    }
}

/// A failed read stays quarantined until a new store is created at relaunch.
final class PersistenceStore {
    let directory: URL
    private let fileOperations: any PersistenceFileOperations
    private(set) var writeCounts: [String: Int] = [:]
    private(set) var writeBytes: [String: Int] = [:]
    private var unreadable: Set<String> = []
    private var lastBytes: [String: Data] = [:]
    private var lastValues: [String: (value: any Equatable, schema: Int?)] = [:]
    private var pendingDirectorySync: Set<String> = []
    private var readingEncoders: [String: ReadingCacheEncoder] = [:]
    var trendEncodeCount: Int { readingEncoders.values.reduce(0) { $0 + $1.trendEncodeCount } }

    init(directory: URL, fileOperations: any PersistenceFileOperations = LocalPersistenceFileOperations()) {
        self.directory = directory
        self.fileOperations = fileOperations
    }

    func markUnreadable(name: String) { unreadable.insert(name) }

    func remove<Value>(_ file: PersistenceFile<Value>) throws {
        try validateName(file.name, maximumBytes: file.maximumBytes)
        lastValues.removeValue(forKey: file.name)
        readingEncoders.removeValue(forKey: file.name)
        guard !unreadable.contains(file.name) else { throw PersistenceError.unreadable }
        do {
            try withDirectory(create: false) { directoryFD in
                do { _ = try readData(file.name, maximumBytes: file.maximumBytes, directoryFD: directoryFD) }
                catch InternalError.missing { return }
                catch { unreadable.insert(file.name); throw PersistenceError.unreadable }
                guard unlinkat(directoryFD, file.name, 0) == 0 else { throw PersistenceError.unavailable }
            }
            lastBytes.removeValue(forKey: file.name)
        } catch InternalError.missing { lastBytes.removeValue(forKey: file.name) }
    }

    func load<Value>(_ file: PersistenceFile<Value>) -> PersistenceLoad<Value> {
        guard !unreadable.contains(file.name) else { return .unreadable }
        do {
            try validateName(file.name, maximumBytes: file.maximumBytes)
            let data = try withDirectory(create: false) { try readData(file.name, maximumBytes: file.maximumBytes, directoryFD: $0) }
            let value: Value
            if let version = file.schemaVersion {
                let envelope = try JSONDecoder().decode(PersistenceEnvelope<Value>.self, from: data)
                guard envelope.schemaVersion == version else { throw PersistenceError.unsupportedSchema }
                value = envelope.value
            } else {
                value = try JSONDecoder().decode(Value.self, from: data)
            }
            try file.validate(value)
            lastBytes[file.name] = data
            lastValues.removeValue(forKey: file.name)
            return .loaded(value)
        } catch InternalError.missing {
            lastBytes.removeValue(forKey: file.name)
            lastValues.removeValue(forKey: file.name)
            return .missing
        } catch {
            unreadable.insert(file.name)
            return .unreadable
        }
    }

    @discardableResult
    func save<Value>(_ value: Value, to file: PersistenceFile<Value>) throws -> Bool {
        try file.validate(value)
        return try save(value, name: file.name, maximumBytes: file.maximumBytes, schemaVersion: file.schemaVersion)
    }

    /// Retains the existing Encodable save API used by cloud state callers.
    @discardableResult
    func save<Value: Encodable>(_ value: Value, name: String, maximumBytes: Int = 2_097_152,
                                schemaVersion: Int? = nil) throws -> Bool {
        try validateName(name, maximumBytes: maximumBytes)
        guard !unreadable.contains(name) else { throw PersistenceError.unreadable }
        let data: Data
        if let previous = lastValues[name], previous.schema == schemaVersion,
           previous.value.persistenceEquals(value), let cached = lastBytes[name] {
            data = cached
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let readings = value as? [String: ReadingCache] {
                let codec = readingEncoders[name] ?? ReadingCacheEncoder()
                readingEncoders[name] = codec
                data = try codec.encode(readings, schemaVersion: schemaVersion, encoder: encoder)
            } else if let schemaVersion {
                data = try encoder.encode(PersistenceEnvelope(schemaVersion: schemaVersion, value: value))
            } else {
                data = try encoder.encode(value)
            }
        }
        guard data.count <= maximumBytes else { throw PersistenceError.tooLarge }
        return try withDirectory(create: true) { directoryFD in
            // Check the live destination even when our cached bytes have not changed.
            let existing: Data?
            do { existing = try readData(name, maximumBytes: maximumBytes, directoryFD: directoryFD) }
            catch InternalError.missing { existing = nil }
            catch { unreadable.insert(name); throw PersistenceError.unreadable }
            if existing == data, !pendingDirectorySync.contains(name) {
                remember(value, data: data, name: name, schemaVersion: schemaVersion)
                return false
            }
            let temporary = ".\(UUID().uuidString).tmp"
            let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { throw PersistenceError.unavailable }
            var fileOpen = true
            defer {
                if fileOpen { close(fd) }
                unlinkat(directoryFD, temporary, 0)
            }
            guard fchmod(fd, mode_t(0o600)) == 0 else { throw PersistenceError.unavailable }
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw PersistenceError.unavailable }
                    offset += written
                }
            }
            try fileOperations.synchronize(fd)
            let closeResult = close(fd)
            fileOpen = false
            guard closeResult == 0 else { throw PersistenceError.unavailable }
            try fileOperations.rename(temporary, to: name, in: directoryFD)
            // A failed directory sync leaves the new bytes visible but not confirmed durable.
            // Even a subsequent load must not let an identical save skip the retry.
            pendingDirectorySync.insert(name)
            try fileOperations.synchronize(directoryFD)
            pendingDirectorySync.remove(name)
            remember(value, data: data, name: name, schemaVersion: schemaVersion)
            writeCounts[name, default: 0] += 1
            writeBytes[name, default: 0] += data.count
            return true
        }
    }

    private func remember<Value>(_ value: Value, data: Data, name: String, schemaVersion: Int?) {
        lastBytes[name] = data
        if !(Value.self is AnyClass), let value = value as? any Equatable { lastValues[name] = (value, schemaVersion) }
        else { lastValues.removeValue(forKey: name) }
    }

    private enum InternalError: Error { case missing }

    private func validateName(_ name: String, maximumBytes: Int) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
              maximumBytes > 0, maximumBytes < Int.max else { throw PersistenceError.invalidFile }
    }

    private func withDirectory<Result>(create: Bool, _ body: (Int32) throws -> Result) throws -> Result {
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { throw InternalError.missing }
            throw PersistenceError.unavailable
        }
        defer { close(fd) }
        if create, fchmod(fd, mode_t(0o700)) != 0 { throw PersistenceError.unavailable }
        return try body(fd)
    }

    private func readData(_ name: String, maximumBytes: Int, directoryFD: Int32) throws -> Data {
        // O_NONBLOCK keeps a malicious FIFO from hanging before the regular-file check.
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { throw InternalError.missing }
            throw PersistenceError.unreadable
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw PersistenceError.invalidFile }
        guard info.st_size >= 0, info.st_size <= maximumBytes else { throw PersistenceError.tooLarge }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(maximumBytes + 1, 65_536))
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, maximumBytes + 1 - data.count)) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw PersistenceError.unreadable }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= maximumBytes else { throw PersistenceError.tooLarge }
        }
    }
}

private extension Equatable {
    func persistenceEquals(_ other: Any) -> Bool { (other as? Self) == self }
}
