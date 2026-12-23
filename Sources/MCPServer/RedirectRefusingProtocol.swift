import Foundation

/// 远程 MCP 的请求一律不跟重定向(ADR-0018「实施记录:远程 server 的重定向」;与模型客户端同一口径,ADR-0040)。
///
/// 系统默认会跟,跟的时候只摘掉 Authorization,配置里别的请求头(X-Api-Key 之类)与 307 / 308 的正文原样送到新地址。
/// SDK 的传输只收 URLSessionConfiguration,挂不上会话代理,所以走 `protocolClasses` 这个公开的口子:那个会话的 http(s) 请求
/// 都由这里用自己的会话代发、回包原样转交,遇到重定向就停在这里
final class RedirectRefusingProtocol: URLProtocol, URLSessionDataDelegate, @unchecked Sendable {
    private static let reportsKey = "Vela.MCPRedirectRefused.reports"

    /// 代发用的会话,全部连接共用,所以放宽每主机的连接数:每个 server 的长连接流要一直占一条,文档写的默认上限是 6 条
    /// (本机回环实测 30 条也没被卡,别的主机没测)。
    /// 多久没数据算断由来请求的那个会话管,到点它会叫停这里:这边要是留着默认的 60 秒,会赶在配置的 65 秒前头断掉(实测给 63 秒的 61 秒就断)
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 64
        configuration.timeoutIntervalForRequest = configuration.timeoutIntervalForResource
        // 系统的缓存落在磁盘上,连请求头一起存:令牌不进去
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private let lock = NSLock()
    private var forwarding: URLSessionDataTask?
    private var closed = false

    /// 用这份配置建的会话,请求都经这里
    static func install(in configuration: URLSessionConfiguration) {
        configuration.protocolClasses = [RedirectRefusingProtocol.self] + (configuration.protocolClasses ?? [])
    }

    /// 给 MCP 自己的请求做记号:遇到重定向报错,说清指到哪个主机。没记号的(SDK 的 OAuth 登录借同一份配置发的)
    /// 同样不跟,但把 3xx 原样交回去——它要从 Location 里取授权码
    static func reportingRedirects(_ request: URLRequest) -> URLRequest {
        guard let marked = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return request }
        setProperty(true, forKey: reportsKey, in: marked)
        return marked as URLRequest
    }

    // MARK: URLProtocol

    override static func canInit(with request: URLRequest) -> Bool {
        ["http", "https"].contains(request.url?.scheme?.lowercased())
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var outgoing = request
        do {
            // 会话把正文换成流才交过来,读回整段再代发:流只能发一遍,碰上要重发的(server 回 401 要 Basic / Digest 认证)
            // 系统拿不到新的流,请求就一直挂到时限,而不是立刻报 401(实测)
            if let stream = request.httpBodyStream { outgoing.httpBody = try Self.readAll(stream) }
        } catch {
            return finish(error)
        }
        let task = Self.session.dataTask(with: outgoing)
        task.delegate = self
        lock.withLock { forwarding = task }
        task.resume()
    }

    override func stopLoading() {
        _ = close()
        lock.withLock { forwarding }?.cancel()
    }

    private static func readAll(_ stream: InputStream) throws -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.requestBodyStreamExhausted) }
            if count == 0 { return data }
            data.append(contentsOf: buffer[..<count])
        }
    }

    // MARK: 转交回包

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest destination: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if Self.property(forKey: Self.reportsKey, in: request) != nil {
            finish(Self.refusal(status: response.statusCode, from: request.url, to: destination.url))
        }
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard !isClosed else { return completionHandler(.cancel) }
        // 授权服务限流是一时的,当网络错误报:交回去的话,SDK 把 4xx 一律当成续期令牌不认了,又不说是几
        if (response as? HTTPURLResponse)?.statusCode == 429, Self.property(forKey: Self.reportsKey, in: request) == nil {
            finish(Self.rateLimited)
            return completionHandler(.cancel)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isClosed else { return }
        client?.urlProtocol(self, didLoad: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error)
    }

    /// 收场只报一次:报过(或那头已经不要了)之后,代发的那个请求再怎么结束都不转交
    private func finish(_ error: Error?) {
        guard close() else { return }
        if let error {
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    /// 第一个来关的拿到 true
    private func close() -> Bool {
        lock.withLock {
            defer { closed = true }
            return !closed
        }
    }

    // MARK: 说清楚

    private static let rateLimited = NSError(domain: "Vela.MCPLoginRateLimited", code: 429, userInfo: [
        NSLocalizedDescriptionKey: "授权服务说请求太频繁(HTTP 429)",
    ])

    /// 错误要穿过系统的网络栈才到 SDK 手里,所以用 NSError,文字放在 userInfo 里跟着走。
    /// 只写到主机与端口:路径与查询参数里可能带着令牌
    private static func refusal(status: Int, from source: URL?, to destination: URL?) -> NSError {
        let place = origin(of: destination) ?? "别处"
        let target = place == origin(of: source) ? "同一主机 \(place) 的别的路径" : " \(place)"
        return NSError(domain: "Vela.MCPRedirectRefused", code: status, userInfo: [
            NSLocalizedDescriptionKey: "server 回了重定向(HTTP \(status)),指到\(target);重定向一律不跟,地址真换了就改配置里的 url",
        ])
    }

    private static func origin(of url: URL?) -> String? {
        guard let url, let full = URLComponents(url: url, resolvingAgainstBaseURL: true), full.host != nil else { return nil }
        var origin = URLComponents()
        origin.scheme = full.scheme?.lowercased()
        origin.encodedHost = full.encodedHost?.lowercased()
        origin.port = full.port
        return origin.string
    }
}
