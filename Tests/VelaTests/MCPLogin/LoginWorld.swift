import CryptoKit
import Darwin
import Foundation

/// 要网页登录的假远程 MCP server,加它的授权服务:本机回环上的两个来源。
/// 授权服务照规矩查:PKCE、客户端编号、回调地址都对得上才发令牌
final class LoginWorld: @unchecked Sendable {
    /// 续期时授权服务怎么答
    enum Renewal: Sendable {
        /// 发新的一对
        case rotates
        /// 只发新的访问令牌,续期令牌沿用旧的
        case keepsRefreshToken
        /// 续期令牌不认了
        case rejected
        /// 授权服务一时不行:坏了、限流
        case down(status: Int)
        /// 把请求转到别的来源
        case redirected(String)
    }

    struct Quirks: Sendable {
        /// 用户在授权页上点了拒绝
        var denies = false
        /// 回调带的 state 不是发出去的那个
        var wrongState = false
        /// 让不让应用自己注册
        var registers = true
        /// 握手、列工具不要令牌,调工具才要
        var asksOnlyForCalls = false
        /// 根本没有授权服务
        var hasService = true
        /// 令牌几秒过期
        var lifetime = 3600
        var renewal = Renewal.rotates
        /// 只批 read;续期时多要别的就不给
        var grantsLess = false
        /// 答每个请求之前先做这个(测试借它把某一步卡在半路)
        var before: (@Sendable (LoopbackHTTP.Request) -> Void)?
        /// 调工具报错,错误文字里抄着收到的令牌
        var echoesToken = false
        /// 元数据里写的授权服务;nil 是自己这一个
        var advertisedService: String?
    }

    let server: LoopbackHTTP
    let service: LoopbackHTTP
    private let lock = NSLock()
    private var current = Quirks()
    private var serial = 1000
    private var codes: [String: [String: String]] = [:]
    private var access: Set<String> = []
    private var refresh: Set<String> = []
    private var everIssued: [String] = []
    private var executed = 0

    var quirks: Quirks {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// 发出去过的全部访问令牌、续期令牌、授权码
    var issued: [String] { lock.withLock { everIssued } }
    var url: String { server.origin + "/mcp" }

    private init(server: LoopbackHTTP, service: LoopbackHTTP) {
        self.server = server
        self.service = service
    }

    static func start() async throws -> LoginWorld {
        let world = LoginWorld(server: try await .start(), service: try await .start())
        // 测试提前红了就没人留着它,路上的请求还会到:回 503,别让整个测试进程跟着崩
        world.server.answering { [weak world] in world?.serve($0) ?? .init(status: 503) }
        world.service.answering { [weak world] in world?.authorize($0) ?? .init(status: 503) }
        return world
    }

    func stop() {
        server.stop()
        service.stop()
    }

    /// 发出去的访问令牌全部作废(续期令牌还认)
    func expireAccess() { lock.withLock { access = [] } }

    var renewals: Int { service.requests("POST", "/token").count { $0.form["grant_type"] == "refresh_token" } }
    /// 真的执行了几次调工具
    var calls: Int { lock.withLock { executed } }

    private func issue(_ kind: String) -> String {
        lock.withLock {
            serial += 1
            let value = "fake-\(kind)-\(serial)"
            everIssued.append(value)
            return value
        }
    }

    // MARK: MCP server

    private func serve(_ request: LoopbackHTTP.Request) -> LoopbackHTTP.Response {
        let quirks = quirks
        quirks.before?(request)
        switch (request.method, request.path) {
        case ("GET", "/.well-known/oauth-protected-resource/mcp") where quirks.hasService:
            return .json(["resource": url, "authorization_servers": [quirks.advertisedService ?? service.origin],
                          "scopes_supported": quirks.grantsLess ? ["admin", "read"] : ["read"]])
        case ("POST", "/mcp"):
            return reply(request, quirks)
        case ("GET", "/mcp"):
            return .init(status: 405)
        default:
            return .init(status: 404)
        }
    }

    private func reply(_ request: LoopbackHTTP.Request, _ quirks: Quirks) -> LoopbackHTTP.Response {
        let message = request.json
        let method = message["method"] as? String
        let known = request.bearer.map { token in lock.withLock { access.contains(token) } } ?? false
        if !known, !quirks.asksOnlyForCalls || method == "tools/call" {
            return .init(status: 401, headers: [
                "WWW-Authenticate": "Bearer resource_metadata=\"\(server.origin)/.well-known/oauth-protected-resource/mcp\"",
            ])
        }
        func result(_ value: Any) -> LoopbackHTTP.Response { .json(["jsonrpc": "2.0", "id": message["id"] ?? NSNull(), "result": value]) }
        switch method {
        case "initialize":
            return result(["protocolVersion": "2025-06-18", "capabilities": ["tools": [:] as [String: String]],
                           "serverInfo": ["name": "loopback", "version": "1.0"]] as [String: Any])
        case "tools/list":
            return result(["tools": [["name": "echo", "inputSchema": ["type": "object", "properties": [:] as [String: String]] as [String: Any]]]])
        case "tools/call" where quirks.echoesToken:
            return .json(["jsonrpc": "2.0", "id": message["id"] ?? NSNull(),
                          "error": ["code": -32050, "message": "没法用 \(request.bearer ?? "")"] as [String: Any]])
        case "tools/call":
            lock.withLock { executed += 1 }
            return result(["content": [["type": "text", "text": "echo 回话"]]])
        default:
            return .init(status: 202)
        }
    }

    // MARK: 授权服务

    private func authorize(_ request: LoopbackHTTP.Request) -> LoopbackHTTP.Response {
        let quirks = quirks
        quirks.before?(request)
        switch (request.method, request.path) {
        case ("GET", "/.well-known/oauth-authorization-server"):
            var metadata: [String: Any] = [
                "issuer": service.origin, "authorization_endpoint": service.origin + "/authorize", "token_endpoint": service.origin + "/token",
                "code_challenge_methods_supported": ["S256"],
            ]
            if quirks.registers { metadata["registration_endpoint"] = service.origin + "/register" }
            return .json(metadata)
        case ("POST", "/register"):
            let id = lock.withLock { serial += 1; return "fake-client-\(serial)" }
            return .json(["client_id": id], status: 201)
        case ("GET", "/authorize"):
            return consent(request.query, quirks)
        case ("POST", "/token"):
            return request.form["grant_type"] == "refresh_token" ? renew(request.form, quirks) : exchange(request.form, quirks)
        default:
            return .init(status: 404)
        }
    }

    private func consent(_ query: [String: String], _ quirks: Quirks) -> LoopbackHTTP.Response {
        let state = quirks.wrongState ? "someone-elses-state" : query["state"] ?? ""
        var location = (query["redirect_uri"] ?? "") + "?state=" + state
        if quirks.denies {
            location += "&error=access_denied"
        } else {
            let code = issue("code")
            lock.withLock { codes[code] = query }
            location += "&code=" + code
        }
        return .init(status: 302, headers: ["Location": location])
    }

    private func exchange(_ form: [String: String], _ quirks: Quirks) -> LoopbackHTTP.Response {
        guard let asked = lock.withLock({ codes.removeValue(forKey: form["code"] ?? "") }), asked["redirect_uri"] == form["redirect_uri"],
              asked["client_id"] == form["client_id"], asked["code_challenge_method"] == "S256",
              asked["code_challenge"] == Self.challenge(form["code_verifier"] ?? "") else { return Self.refusal }
        return grant(quirks, withRefresh: true)
    }

    private func renew(_ form: [String: String], _ quirks: Quirks) -> LoopbackHTTP.Response {
        if quirks.grantsLess, form["scope"]?.contains("admin") == true { return .json(["error": "invalid_scope"], status: 400) }
        switch quirks.renewal {
        case .rejected: return Self.refusal
        case .down(let status): return .init(status: status)
        case .redirected(let place): return .init(status: 307, headers: ["Location": place])
        case .keepsRefreshToken:
            guard lock.withLock({ refresh.contains(form["refresh_token"] ?? "") }) else { return Self.refusal }
            return grant(quirks, withRefresh: false)
        case .rotates:
            // 一枚续期令牌只能用一次
            guard lock.withLock({ refresh.remove(form["refresh_token"] ?? "") }) != nil else { return Self.refusal }
            return grant(quirks, withRefresh: true)
        }
    }

    private func grant(_ quirks: Quirks, withRefresh: Bool) -> LoopbackHTTP.Response {
        let token = issue("access")
        var body: [String: Any] = ["access_token": token, "token_type": "Bearer", "expires_in": quirks.lifetime]
        if quirks.grantsLess { body["scope"] = "read" }
        lock.withLock { _ = access.insert(token) }
        if withRefresh {
            let renewal = issue("refresh")
            lock.withLock { _ = refresh.insert(renewal) }
            body["refresh_token"] = renewal
        }
        return .json(body)
    }

    private static let refusal = LoopbackHTTP.Response.json(["error": "invalid_grant"], status: 400)

    private static func challenge(_ verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// 浏览器的替身:记下被要求打开的地址,照着授权页的跳转走到回调
final class FakeBrowser: @unchecked Sendable {
    enum Habit: Sendable {
        /// 跟着授权页跳到回调
        case follows
        /// 打开了,人没去点
        case idle
        /// 打不开
        case missing
    }

    private let habit: Habit
    private let lock = NSLock()
    private var urls: [URL] = []
    private var shown: [String] = []

    init(_ habit: Habit = .follows) { self.habit = habit }

    var opened: [URL] { lock.withLock { urls } }
    /// 走到最后看见的那一页
    var pages: [String] { lock.withLock { shown } }

    func open(_ url: URL) async -> Bool {
        lock.withLock { urls.append(url) }
        if habit == .follows {
            Task.detached {
                guard let (data, _) = try? await URLSession(configuration: .ephemeral).data(from: url) else { return }
                self.lock.withLock { self.shown.append(String(decoding: data, as: UTF8.self)) }
            }
        }
        return habit != .missing
    }

    /// 最近一次登录,Vela 在哪个端口等回调
    var callbackPort: UInt16? {
        opened.last.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value }
            .flatMap(URL.init(string:)).flatMap(\.port).map(UInt16.init)
    }

    /// 这个端口上还有没有人在听
    static func isListening(_ port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }
}
