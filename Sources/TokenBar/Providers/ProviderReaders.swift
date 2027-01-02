import Foundation
import CryptoKit
import CoreFoundation
import Darwin
import TokenBarWidgetShared

extension ProviderClient {
    static func validatedURL(_ location: String) throws -> URL {
        guard let parts = URLComponents(string: location), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let url = parts.url else { throw ProviderError.invalidConfiguration }
        return url
    }

    static func buildSSHArguments(host: String, path: String, useSudo: Bool = false) throws -> [String] {
        guard host.range(of: "\\A[A-Za-z0-9][A-Za-z0-9._-]{0,100}\\z", options: .regularExpression) != nil,
              path.hasPrefix("/"), path.utf8.count <= 4_096,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ProviderError.invalidConfiguration
        }
        // SSH passes its command through the remote login shell. A single quoted
        // word with escaped quotes keeps spaces/metacharacters inside the path.
        let quotedPath = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = (useSudo ? "sudo -n cat -- " : "cat -- ") + quotedPath
        return ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
                "-o", "RequestTTY=no", "-o", "ClearAllForwardings=yes", "-o", "ForwardAgent=no",
                "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no", "-o", "ConnectTimeout=8",
                "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=1", "--", host, command]
    }

    static func readFile(_ path: String) throws -> Data {
        let expanded = NSString(string: path).expandingTildeInPath
        guard expanded.hasPrefix("/"), !expanded.utf8.contains(0) else { throw ProviderError.invalidConfiguration }
        // Validate the opened descriptor so a path swap cannot redirect the read.
        let descriptor = open(expanded, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw errno == ELOOP ? ProviderError.invalidData : ProviderError.invalidConfiguration }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw ProviderError.invalidConfiguration }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0,
              info.st_size <= maximumBytes else { throw ProviderError.invalidData }
        do {
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
            guard data.count <= maximumBytes else { throw ProviderError.invalidData }
            return data
        } catch let error as ProviderError { throw error }
        catch { throw ProviderError.invalidConfiguration }
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= maximumBytes,
              let value = try? JSONSerialization.jsonObject(with: data), let object = value as? [String: Any] else { throw ProviderError.invalidData }
        return object
    }
    static func accountID(_ value: [String: Any]) -> String? { identifier(value["id"]) }
    static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }
    static func boolean(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    static func percentage(_ value: Any?) throws -> Double {
        guard let value = number(value), (0...100).contains(value) else { throw ProviderError.invalidData }
        return value
    }

    // Convert the provider's decimal inputs before subtraction or division.
    // Binary arithmetic alone makes 100 - 99.7 look smaller than 0.3, and
    // 100 * 0.29 / 1 smaller than 29. Do not round supplied measurements.
    private static func decimal(_ value: Double) -> Decimal? {
        Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func derivedPercent(_ value: Decimal?, fallback: Double) -> Double {
        // Only partial balances reach this helper. Decimal has a narrower
        // exponent range than Double; a tiny nonzero reading is still partial.
        let partial = min(100.0.nextDown, max(Double.leastNonzeroMagnitude, fallback))
        guard let value, !value.isNaN, value > 0, value < 100,
              let result = Double(value.description), result > 0, result < 100 else { return partial }
        // Decimal-to-Double conversion may land exactly on a higher tenth.
        if (result * 10).rounded() == result * 10, let converted = decimal(result), converted > value {
            return result.nextDown
        }
        return result
    }

    static func remainingPercent(used raw: Any?) throws -> Double {
        let used = try percentage(raw)
        if used.rounded() == used { return 100 - used }
        return derivedPercent(decimal(used).map { 100 - $0 }, fallback: 100 - used)
    }

    static func remainingPercent(remaining: Double, limit: Double) -> Double {
        if remaining == 0 { return 0 }
        if remaining == limit { return 100 }
        let ratio = decimal(remaining).flatMap { amount in
            decimal(limit).map { total in 100 * amount / total }
        }
        return derivedPercent(ratio, fallback: 100 * remaining / limit)
    }

    static func nonnegativeInteger(_ value: Any?) -> Int? {
        guard let value = number(value), value >= 0, value < Double(Int.max), value.rounded() == value else { return nil }
        return Int(value)
    }
    static func resetCardCount(_ value: Any?) -> Int? {
        guard let count = nonnegativeInteger(value), count <= TokenBarWidgetConstants.maximumResetCards else { return nil }
        return count
    }
    static func secret(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= 128 * 1_024,
              !value.contains(where: { $0.isWhitespace || $0.isNewline || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true }) else { return nil }
        return value
    }
    static func identifier(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty, value.count <= 256,
              value.range(of: "^[A-Za-z0-9._:@+/-]+$", options: .regularExpression) != nil else { return nil }
        return value
    }
    static func safeName(_ value: Any?) -> String? {
        guard let value = value as? String, (1...80).contains(value.count),
              value.range(of: "^[\\p{L}\\p{N} .·（）()_+/-]+$", options: .regularExpression) != nil,
              value.range(of: "bearer|secret|eyJ|sk-", options: [.caseInsensitive, .regularExpression]) == nil else { return nil }
        return value
    }
    static func safePlanName(_ value: Any?) -> String? {
        guard let value = value as? String, (1...64).contains(value.count),
              value.range(of: "\\A[\\p{L}\\p{N} .·()_+/-]+\\z", options: .regularExpression) != nil,
              value.range(of: "secret|bearer|eyJ|sk-", options: [.caseInsensitive, .regularExpression]) == nil else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
    static func safeEmail(_ value: Any?) -> String? {
        guard let value = value as? String, value.count <= 254,
              value.range(of: "^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,63}$", options: .regularExpression) != nil else { return nil }
        return value
    }
    private static let isoFormatterLock = NSLock()
    private static let fractionalISOFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plainISOFormatter = ISO8601DateFormatter()
    fileprivate static let retryAfterLock = NSLock()
    fileprivate static let retryAfterFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    static func date(_ raw: Any?) -> Date? {
        let result: Date?
        if let epoch = number(raw) { result = Date(timeIntervalSince1970: epoch > 1e12 ? epoch / 1_000 : epoch) }
        else if let value = raw as? String {
            if let fast = QuotaUsageTrend.instant(value) {
                result = fast
            } else {
                isoFormatterLock.lock()
                result = fractionalISOFormatter.date(from: value) ?? plainISOFormatter.date(from: value)
                isoFormatterLock.unlock()
            }
        } else { result = nil }
        guard let result, result.timeIntervalSince1970 >= 1_577_836_800, result.timeIntervalSince1970 <= 4_102_444_800 else { return nil }
        return result
    }
    static func start(_ reset: Date?, seconds: Double?) -> Date? {
        guard let reset, let seconds, seconds > 0, seconds <= 366 * 86_400 else { return nil }
        return reset.addingTimeInterval(-seconds)
    }
    static func label(_ id: String, seconds: Double? = nil) -> String {
        if seconds == 18_000 { return "5 小时" }; if seconds == 604_800 { return "每周" }; if seconds == 86_400 { return "每日" }
        return ["five_hour": "5 小时", "seven_day": "每周", "weekly": "每周", "monthly": "每月", "daily": "每日", "seven_day_opus": "Opus 每周", "seven_day_sonnet": "Sonnet 每周", "seven_day_oauth_apps": "OAuth 应用每周", "credits": "可用点数"][id] ?? "额度窗口"
    }
    static func applyCredits(_ raw: Any?, to reading: inout AccountReading) {
        guard let value = raw as? [String: Any] else { return }
        if boolean(value["unlimited"]) == true { reading.unlimitedCredits = true; return }
        let rawAmount = value["remaining"] ?? value["balance"]
        let amount = number(rawAmount) ?? (rawAmount as? String).flatMap {
            guard $0.utf8.prefix(65).count <= 64,
                  $0.range(of: "^\\d+(?:\\.\\d+)?$", options: .regularExpression) != nil else { return nil }
            return Double($0)
        }
        if let amount, amount.isFinite, amount >= 0, amount <= 9_007_199_254_740_991 { reading.credits = amount }
    }
    static func applyResetCards(_ raw: Any?, to reading: inout AccountReading) {
        guard let value = raw as? [String: Any], let count = resetCardCount(value["available"] ?? value["available_count"]) else { return }
        reading.resetCardsAvailable = count
        if let values = value["cards"] as? [[String: Any]] { reading.resetCards = cards(values) }
    }
    static func cards(_ values: [[String: Any]]) -> [ResetCard] {
        values.prefix(100).map { value in
            let status = value["status"] as? String ?? "unknown"
            let rawType = value["resetType"] as? String ?? value["reset_type"] as? String
            let resetType = rawType.flatMap { ["full", "five_hour", "weekly"].contains($0) ? $0 : nil }
            return ResetCard(status: ["available", "redeemed", "expired", "redeeming"].contains(status) ? status : "unknown",
                             expiresAt: date(value["expiresAt"] ?? value["expires_at"]),
                             startsAt: date(value["startsAt"] ?? value["starts_at"]),
                             grantedAt: date(value["grantedAt"] ?? value["granted_at"]), resetType: resetType)
        }
    }
    static func identity(provider: String, accountID: String) -> String {
        SHA256.hash(data: Data((provider.lowercased() + "\u{0}" + accountID).utf8)).hexString
    }
    static func jwtSubject(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var segment = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        segment += String(repeating: "=", count: (4 - segment.count % 4) % 4)
        guard let data = Data(base64Encoded: segment), let value = try? object(data) else { return nil }
        return identifier(value["sub"])
    }
}

protocol PooledHTTPTaskHandler: AnyObject, Sendable {
    func didReceive(response: URLResponse, task: URLSessionDataTask, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    func didReceive(data: Data, task: URLSessionDataTask)
    func didComplete(error: Error?, task: URLSessionTask)
    func willRedirect(task: URLSessionTask, completionHandler: @escaping (URLRequest?) -> Void)
}

/// Shares HTTP/2 & TLS connections within one configured boundary while keeping
/// cookie/cache isolation, redirect blocking, and per-task streaming byte caps.
/// The delegate multiplexer is a separate object so `URLSession`'s strong
/// delegate reference never creates a retain cycle with `HTTPSessionPool`.
final class HTTPSessionPool: @unchecked Sendable {
    private final class Multiplexer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [Int: any PooledHTTPTaskHandler] = [:]

        func register(_ handler: any PooledHTTPTaskHandler, for identifier: Int) {
            lock.lock()
            handlers[identifier] = handler
            lock.unlock()
        }

        func unregister(_ identifier: Int) {
            lock.lock()
            handlers.removeValue(forKey: identifier)
            lock.unlock()
        }

        private func handler(for identifier: Int) -> (any PooledHTTPTaskHandler)? {
            lock.lock()
            defer { lock.unlock() }
            return handlers[identifier]
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let handler = handler(for: dataTask.taskIdentifier) else { completionHandler(.cancel); return }
            handler.didReceive(response: response, task: dataTask, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            handler(for: dataTask.taskIdentifier)?.didReceive(data: data, task: dataTask)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let handler = handlers.removeValue(forKey: task.taskIdentifier)
            lock.unlock()
            handler?.didComplete(error: error, task: task)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let handler = handler(for: task.taskIdentifier) else { completionHandler(nil); return }
            handler.willRedirect(task: task, completionHandler: completionHandler)
        }
    }

    private let multiplexer = Multiplexer()
    private let session: URLSession

    init(configuration: URLSessionConfiguration, requestTimeout: TimeInterval, resourceTimeout: TimeInterval) {
        let copy = configuration.copy() as! URLSessionConfiguration
        copy.timeoutIntervalForRequest = requestTimeout
        copy.timeoutIntervalForResource = resourceTimeout
        copy.httpCookieStorage = nil
        copy.httpShouldSetCookies = false
        copy.urlCache = nil
        copy.urlCredentialStorage = nil
        session = URLSession(configuration: copy, delegate: multiplexer, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func startTask(for request: URLRequest, handler: any PooledHTTPTaskHandler) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        multiplexer.register(handler, for: task.taskIdentifier)
        task.resume()
        return task
    }

    func detach(_ task: URLSessionDataTask?) {
        guard let task else { return }
        multiplexer.unregister(task.taskIdentifier)
        task.cancel()
    }
}

/// Enforces redirect blocking and streaming byte caps on top of a pooled session.
final class BoundedHTTPReader: NSObject, PooledHTTPTaskHandler, @unchecked Sendable {
    private let pool: HTTPSessionPool
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var cancelled = false
    private var oauthRequest = false
    private var responseStatus = 200

    init(pool: HTTPSessionPool) {
        self.pool = pool
    }

    convenience init(configuration: URLSessionConfiguration) {
        self.init(pool: HTTPSessionPool(configuration: configuration, requestTimeout: 15, resourceTimeout: 15))
    }

    func read(_ request: URLRequest) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled { lock.unlock(); continuation.resume(throwing: ProviderError.unavailable); return }
                self.continuation = continuation
                oauthRequest = request.httpMethod == "POST" && ["auth.openai.com", "console.anthropic.com"].contains(request.url?.host ?? "")
                let task = pool.startTask(for: request, handler: self)
                self.task = task
                lock.unlock()
            }
        } onCancel: { self.cancel() }
    }

    static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After"), raw.utf8.count <= 128 else { return nil }
        // HTTP delay-seconds is ASCII digits only; cap upstream advice at one day.
        if !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = TimeInterval(raw) {
            return min(seconds, 86_400)
        }
        guard raw.utf8.count == 29 else { return nil }
        ProviderClient.retryAfterLock.lock()
        let parsed = ProviderClient.retryAfterFormatter.date(from: raw)
        let date = parsed.flatMap { ProviderClient.retryAfterFormatter.string(from: $0) == raw ? $0 : nil }
        ProviderClient.retryAfterLock.unlock()
        return date.map { min(86_400, max(0, $0.timeIntervalSince(now))) }
    }

    private func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        finish(.failure(ProviderError.unavailable), abortTask: true)
    }

    private func finish(_ result: Result<Data, Error>, abortTask: Bool) {
        lock.lock()
        guard let continuation else { lock.unlock(); return }
        self.continuation = nil
        let activeTask = self.task
        self.task = nil
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        if abortTask { pool.detach(activeTask) }
        continuation.resume(with: result)
    }

    func didReceive(response: URLResponse, task: URLSessionDataTask, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(ProviderError.invalidData), abortTask: true); return
        }
        lock.lock()
        responseStatus = response.statusCode
        let isOAuth = oauthRequest
        lock.unlock()
        guard (200...299).contains(response.statusCode) || (isOAuth && response.statusCode == 400) else {
            completionHandler(.cancel)
            finish(.failure(response.statusCode == 401 ? ProviderError.unauthorized : response.statusCode == 403 ? ProviderError.needsAuth : response.statusCode == 429 || response.statusCode >= 500 ? ProviderError.rateLimited(retryAfter: Self.retryAfter(response)) : ProviderError.unavailable), abortTask: true)
            return
        }
        guard response.expectedContentLength <= ProviderClient.maximumBytes else {
            completionHandler(.cancel); finish(.failure(ProviderError.invalidData), abortTask: true); return
        }
        completionHandler(.allow)
    }

    func didReceive(data: Data, task: URLSessionDataTask) {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        guard buffer.count + data.count <= ProviderClient.maximumBytes else {
            lock.unlock()
            finish(.failure(ProviderError.invalidData), abortTask: true)
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func didComplete(error: Error?, task: URLSessionTask) {
        lock.lock()
        let data = buffer
        let status = responseStatus
        lock.unlock()
        guard error == nil else { finish(.failure(ProviderError.unavailable), abortTask: false); return }
        if status == 400 {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            finish(.failure(object?["error"] as? String == "invalid_grant" ? ProviderError.needsAuth : ProviderError.unavailable), abortTask: false)
        } else { finish(.success(data), abortTask: false) }
    }

    func willRedirect(task: URLSessionTask, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(.failure(ProviderError.invalidConfiguration), abortTask: true)
    }
}

/// A bounded ACP client. No conversation/session, prompt, execution, or purchase methods.
final class GrokBillingReader: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var bytes = 0
    private var initialized = false
    private var usingLegacyBilling = false
    private var rejectedServerRequests = 0
    private var cancelled = false
    /// Grok CLI 2.x initializes and answers `_x.ai/account/usage` in a few
    /// seconds; 1.x needs about 15 s just to reject that method, then a few
    /// more for `_x.ai/billing`. The legacy request gets its own deadline so a
    /// hung current CLI never waits for the legacy allowance.
    static let timeout: TimeInterval = 30
    static let legacyBillingTimeout: TimeInterval = 20
    private var deadlineGeneration = 0
    static let usageMethod = "_x.ai/account/usage"
    static let legacyBillingMethod = "_x.ai/billing"

    func read(executable: String) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled { lock.unlock(); continuation.resume(throwing: ProviderError.unavailable); return }
                self.continuation = continuation
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = ["agent", "--no-leader", "stdio"]
                process.environment = ProcessInfo.processInfo.environment.merging(["GROK_TELEMETRY_ENABLED": "false"]) { _, new in new }
                process.standardInput = input
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                output.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.receive(handle.availableData) }
                process.terminationHandler = { [weak self] _ in self?.finish(.failure(ProviderError.unavailable)) }
                do {
                    try process.run()
                    let version = ProviderClient.appVersion()
                    send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientCapabilities": [:], "clientInfo": ["name": "TokenBar", "version": version]]])
                    scheduleDeadline(Self.timeout)
                } catch { finish(.failure(ProviderError.unavailable)) }
                lock.unlock()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; self.lock.unlock()
            self.finish(.failure(ProviderError.unavailable))
        }
    }
    private func send(_ value: [String: Any]) {
        guard continuation != nil, var data = try? JSONSerialization.data(withJSONObject: value) else { return }
        guard data.count < 1_024 else { finish(.failure(ProviderError.invalidData)); return }
        data.append(10)
        do { try input.fileHandleForWriting.write(contentsOf: data) }
        catch { finish(.failure(ProviderError.unavailable)) }
    }
    private func receive(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard continuation != nil else { return }
        guard !data.isEmpty else { finish(.failure(ProviderError.unavailable)); return }
        bytes += data.count
        guard bytes <= ProviderClient.maximumBytes else { finish(.failure(ProviderError.invalidData)); return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { finish(.failure(ProviderError.invalidData)); return }
            if message["method"] != nil, let id = message["id"] {
                // Keep all writes below pipe capacity, including a hostile peer
                // that requests permission repeatedly without reading responses.
                rejectedServerRequests += 1
                let boundedID = id is NSNumber || (id as? String).map { $0.utf8.count <= 128 } == true
                guard boundedID, rejectedServerRequests <= 8 else { finish(.failure(ProviderError.invalidData)); return }
                send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Read-only quota client"]])
            } else if message["id"] as? Int == 1 && !initialized {
                guard message["error"] == nil else { finish(.failure(ProviderError.unavailable)); return }
                initialized = true
                send(["jsonrpc": "2.0", "id": 2, "method": Self.usageMethod, "params": [String: Any]()])
            } else if message["id"] as? Int == 2 && initialized && !usingLegacyBilling {
                // Only a CLI that does not know the usage method may fall back;
                // any other error from the current method is a real failure.
                if (message["error"] as? [String: Any])?["code"] as? Int == -32601 {
                    usingLegacyBilling = true
                    scheduleDeadline(Self.legacyBillingTimeout)
                    send(["jsonrpc": "2.0", "id": 3, "method": Self.legacyBillingMethod, "params": ["action": "get"]])
                    continue
                }
                finishWithResult(message); return
            } else if message["id"] as? Int == 3 && usingLegacyBilling {
                finishWithResult(message); return
            }
        }
    }
    /// Replaces any earlier deadline; only the latest one can end the read.
    private func scheduleDeadline(_ seconds: TimeInterval) {
        lock.lock(); deadlineGeneration += 1; let generation = deadlineGeneration; lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let current = self.deadlineGeneration == generation; self.lock.unlock()
            if current { self.finish(.failure(ProviderError.unavailable)) }
        }
    }
    private func finishWithResult(_ message: [String: Any]) {
        guard message["error"] == nil, let result = message["result"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: result) else { finish(.failure(ProviderError.unavailable)); return }
        finish(.success(data))
    }
    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        guard let continuation else { lock.unlock(); return }
        self.continuation = nil
        output.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        try? input.fileHandleForWriting.close()
        let running = process.isRunning
        if running { process.terminate() }
        lock.unlock()
        if running {
            let process = self.process
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        continuation.resume(with: result)
    }
}

/// One source document may contain many configured rows. Share its in-flight
/// read and briefly reuse both success and failure so a poll creates one process.
actor SnapshotSourceCache {
    static let shared = SnapshotSourceCache()
    private struct Entry { let expires: Date; let result: Result<Data, ProviderError> }
    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<Data, Error>] = [:]
    private let ttl: TimeInterval
    init(ttl: TimeInterval = 5) { self.ttl = ttl }

    func read(key: String, loader: @escaping @Sendable () async throws -> Data) async throws -> Data {
        let now = Date()
        if let entry = entries[key], entry.expires > now { return try entry.result.get() }
        if let task = inFlight[key] { return try await task.value }
        let task = Task { try await loader() }
        inFlight[key] = task
        let result: Result<Data, ProviderError>
        do { result = .success(try await task.value) }
        catch { result = .failure(error as? ProviderError ?? .unavailable) }
        inFlight[key] = nil
        entries = entries.filter { $0.value.expires > Date() }
        entries[key] = Entry(expires: Date().addingTimeInterval(ttl), result: result)
        return try result.get()
    }
}

/// Captures bounded stdout only. All production calls choose the fixed SSH
/// executable and validated, read-only arguments above; no shell is run locally.
final class SnapshotProcessReader: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let process = Process()
    private let output = Pipe()
    private var continuation: CheckedContinuation<Data, Error>?
    private var buffer = Data()
    private var cancelled = false
    private var outputEnded = false
    private var exitStatus: Int32?
    private var maximumBytes = ProviderClient.maximumBytes

    func read(executable: String, arguments: [String], timeout: TimeInterval = 20, maximumBytes: Int = ProviderClient.maximumBytes) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled { lock.unlock(); continuation.resume(throwing: ProviderError.unavailable); return }
                self.continuation = continuation
                self.maximumBytes = maximumBytes
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                output.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.receive(handle.availableData) }
                process.terminationHandler = { [weak self] process in self?.exited(process.terminationStatus) }
                do {
                    try process.run()
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(.failure(ProviderError.unavailable)) }
                } catch { finish(.failure(ProviderError.unavailable)) }
                lock.unlock()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; self.lock.unlock()
            self.finish(.failure(ProviderError.unavailable))
        }
    }

    private func receive(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard continuation != nil else { return }
        guard !data.isEmpty else {
            outputEnded = true
            output.fileHandleForReading.readabilityHandler = nil
            completeIfReady()
            return
        }
        guard buffer.count + data.count <= maximumBytes else { finish(.failure(ProviderError.invalidData)); return }
        buffer.append(data)
    }
    private func exited(_ status: Int32) {
        lock.lock(); defer { lock.unlock() }
        exitStatus = status
        if status != 0 { finish(.failure(ProviderError.unavailable)) }
        else { completeIfReady() }
    }
    private func completeIfReady() {
        if outputEnded && exitStatus == 0 { finish(.success(buffer)) }
    }
    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        guard let continuation else { lock.unlock(); return }
        self.continuation = nil
        output.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        let running = process.isRunning
        if running { process.terminate() }
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        if running {
            let process = self.process
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        continuation.resume(with: result)
    }
}
