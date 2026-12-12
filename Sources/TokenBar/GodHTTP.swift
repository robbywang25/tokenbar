import Foundation

enum GodError: Error, LocalizedError, Equatable {
    case invalidResponse, unavailable, timedOut, signedOut, denied, expired, conflict, storage, syncRejected
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "工作台返回的数据未通过校验。"
        case .unavailable: return "暂时无法连接工作台，稍后会重试。"
        case .timedOut: return "工作台响应超时，稍后会自动重试。"
        case .signedOut: return "请重新登录 God 工作台。"
        case .denied: return "此次登录未获授权。"
        case .expired: return "登录确认已过期，请重新开始。"
        case .conflict: return "另一台设备刚更新了数据，正在合并。"
        case .storage: return "登录或同步状态未能安全保存。"
        case .syncRejected: return "工作台未接受同步数据格式。改动已保留在本机，请检查工作台与 TokenBar 版本是否兼容。"
        }
    }
}

struct GodHTTPResponse: Sendable {
    var status: Int
    var data: Data
    var retryAt: Date? = nil
}

struct GodHTTP: @unchecked Sendable {
    private let pool: HTTPSessionPool

    init(configuration: URLSessionConfiguration = .ephemeral) {
        self.pool = HTTPSessionPool(configuration: configuration, requestTimeout: 20, resourceTimeout: 30)
    }

    func send(_ request: URLRequest, limit: Int = 2 * 1024 * 1024) async throws -> GodHTTPResponse {
        try await GodHTTPRequest(pool: pool, limit: limit).run(request)
    }
    static func form(_ values: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return Data(values.sorted { $0.key < $1.key }.map { key, value in
            key.addingPercentEncoding(withAllowedCharacters: allowed)! + "=" + value.addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "&").utf8)
    }
    static func origin(_ value: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { throw GodError.invalidResponse }
        return url
    }
    static func sameOrigin(_ url: URL, _ origin: URL) -> Bool {
        url.scheme == "https" && url.host == origin.host && url.port == origin.port && url.user == nil && url.password == nil && url.fragment == nil
    }
}

/// Pooled task handlers keep large history documents off the main actor, bounded
/// before allocation completes, while reusing TLS/HTTP2 connections across polls.
private final class GodHTTPRequest: NSObject, PooledHTTPTaskHandler, @unchecked Sendable {
    private let pool: HTTPSessionPool
    private let limit: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<GodHTTPResponse, Error>?
    private var task: URLSessionDataTask?
    private var data = Data()
    private var status = 0
    private var retryAt: Date?
    private var cancelled = false
    init(pool: HTTPSessionPool, limit: Int) { self.pool = pool; self.limit = limit }
    func run(_ request: URLRequest) async throws -> GodHTTPResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                self.task = pool.startTask(for: request, handler: self)
                lock.unlock()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; self.lock.unlock()
            self.finish(.failure(CancellationError()), abortTask: true)
        }
    }
    private func finish(_ result: Result<GodHTTPResponse, Error>, abortTask: Bool) {
        lock.lock()
        guard let pending = continuation else { lock.unlock(); return }
        continuation = nil; let activeTask = task; task = nil; data = Data()
        lock.unlock()
        if abortTask { pool.detach(activeTask) }
        pending.resume(with: result)
    }
    func didReceive(response: URLResponse, task: URLSessionDataTask, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.expectedContentLength <= limit,
              http.mimeType == "application/json" || (http.expectedContentLength == 0 && (200...299).contains(http.statusCode)) else {
            completionHandler(.cancel); finish(.failure(GodError.invalidResponse), abortTask: true); return
        }
        let receivedAt = Date()
        let deadline = BoundedHTTPReader.retryAfter(http, now: receivedAt).map { receivedAt.addingTimeInterval($0) }
        lock.lock(); status = http.statusCode; retryAt = deadline; lock.unlock(); completionHandler(.allow)
    }
    func didReceive(data chunk: Data, task: URLSessionDataTask) {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        guard data.count + chunk.count <= limit else { lock.unlock(); finish(.failure(GodError.invalidResponse), abortTask: true); return }
        data.append(chunk); lock.unlock()
    }
    func didComplete(error: Error?, task: URLSessionTask) {
        lock.lock(); let response = GodHTTPResponse(status: status, data: data, retryAt: retryAt); lock.unlock()
        if let error {
            let failure: GodError = (error as? URLError)?.code == .timedOut ? .timedOut : .unavailable
            finish(.failure(failure), abortTask: false)
        } else {
            finish(.success(response), abortTask: false)
        }
    }
    func willRedirect(task: URLSessionTask, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil); finish(.failure(GodError.invalidResponse), abortTask: true)
    }
}
