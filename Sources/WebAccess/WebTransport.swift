import Foundation

public struct WebResponse: Sendable, Equatable {
    public let status: Int
    public let body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

public enum WebTransportError: Error, Equatable {
    case timeout
    case tooLarge
    case unreachable(String)
    /// http 只许本机回环
    case insecure
}

/// 发一个请求。总时限取 `request.timeoutInterval`
public protocol WebTransport: Sendable {
    func send(_ request: URLRequest) async throws -> WebResponse
}

/// 发请求的规矩(ADR-0048 第 10 条):不跟重定向、响应最大 5 MB、http 只许本机回环且回环不走系统代理、
/// 不带也不存 cookie 与缓存
public struct URLSessionWebTransport: WebTransport {
    public static let maxBytes = 5 * 1024 * 1024

    private let protocolClasses: [AnyClass]

    public init() {
        self.init(protocolClasses: [])
    }

    /// `protocolClasses`:测试在进程内顶替网络
    init(protocolClasses: [AnyClass]) {
        self.protocolClasses = protocolClasses
    }

    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        return host == "localhost" || host == "::1" || (host.hasPrefix("127.") && host.split(separator: ".").count == 4
            && host.allSatisfy { $0 == "." || $0.isASCII && $0.isNumber })
    }

    public func send(_ request: URLRequest) async throws -> WebResponse {
        let loopback = Self.isLoopback(request.url?.host())
        let scheme = request.url?.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && loopback) else { throw WebTransportError.insecure }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        if loopback { configuration.connectionProxyDictionary = [:] }
        if !protocolClasses.isEmpty { configuration.protocolClasses = protocolClasses }
        let collector = ResponseCollector(limit: Self.maxBytes)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await collector.run(task)
        } onCancel: {
            task.cancel()
        }
    }
}

/// 收一个请求的响应:超过上限就取消,重定向一律不跟(拿到的就是那个 3xx)
private final class ResponseCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var body = Data()
    private var overflowed = false
    private var continuation: CheckedContinuation<WebResponse, Error>?

    init(limit: Int) {
        self.limit = limit
    }

    func run(_ task: URLSessionDataTask) async throws -> WebResponse {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tooBig = lock.withLock {
            guard !overflowed, body.count + data.count <= limit else {
                overflowed = true
                return true
            }
            body.append(data)
            return false
        }
        if tooBig { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (waiting, data, tooBig) = lock.withLock {
            defer { continuation = nil }
            return (continuation, body, overflowed)
        }
        guard let waiting else { return }
        if tooBig { return waiting.resume(throwing: WebTransportError.tooLarge) }
        if let error { return waiting.resume(throwing: Self.translate(error)) }
        guard let status = (task.response as? HTTPURLResponse)?.statusCode else {
            return waiting.resume(throwing: WebTransportError.unreachable("没有 HTTP 回应"))
        }
        waiting.resume(returning: WebResponse(status: status, body: data))
    }

    private static func translate(_ error: any Error) -> any Error {
        switch (error as? URLError)?.code {
        case .cancelled: CancellationError()
        case .timedOut: WebTransportError.timeout
        default: WebTransportError.unreachable(error.localizedDescription)
        }
    }
}
