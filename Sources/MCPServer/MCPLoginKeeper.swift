import Foundation
import MCP
import Synchronization

/// 一个 server 的登录(server 名 + 地址来源):带令牌、过期了续、记着它要不要登录。
/// agent 用工具只走这里,所以这里没有开浏览器的路:续不上就报「要用户登录」。
///
/// SDK 的 OAuthAuthorizer 不能共用、一碰上 401 就先把手里的令牌清掉,所以每次续期现建一个、给它一份内存里的副本;
/// 钥匙串里那条等有了结论才动——授权服务一时连不上,不该害用户重新登录
actor MCPLoginKeeper {
    private let server: MCPServerConfig
    private let store: any MCPLoginStoring
    private let clientName: String
    private let tune: @Sendable (OAuthConfiguration) -> OAuthConfiguration
    /// 正在续的那一次。续期令牌多半只能用一次:同时来的几个 401 等同一个结果
    private var renewing: Task<Bool, any Error>?
    private var standing = MCPLoginState.unknown
    /// server 上次要登录时说的话;有的 server 握手不要令牌、调工具才要,登录时照它补走一遍
    private(set) var lastChallenge: [String: String]?

    init(server: MCPServerConfig, store: any MCPLoginStoring, clientName: String,
         tune: @escaping @Sendable (OAuthConfiguration) -> OAuthConfiguration) {
        self.server = server
        self.store = store
        self.clientName = clientName
        self.tune = tune
    }

    var state: MCPLoginState { (try? store.load(for: server)) == nil ? standing : .loggedIn }

    /// server 要登录
    func asked(_ challenge: MCPLoginAuthorizer.Challenge) {
        standing = .loggedOut
        lastChallenge = challenge.headers
    }

    /// 连上了。一次 401 都没回、手里也没有令牌的,就是不用登录
    func connected() { if state == .unknown { standing = .notNeeded } }

    /// 用户登录成了
    func put(_ record: MCPLoginRecord) throws {
        do { try store.save(record, for: server) } catch { throw MCPLoginError.notStored(error.localizedDescription) }
    }

    /// 用户退出登录
    func clear() throws {
        try store.delete(for: server)
        standing = .loggedOut
    }

    /// 这次请求带的请求头;过期的不带,让 server 回 401 再续
    nonisolated func header() -> String? {
        guard let record = try? store.load(for: server), !record.token.isExpired() else { return nil }
        return "Bearer \(record.accessToken)"
    }

    /// server 回了 401 / 403:续上了返回 true,请求会重发
    func answer(_ challenge: MCPLoginAuthorizer.Challenge) async throws -> Bool {
        guard challenge.status == 401 else {
            let reason = DefaultOAuthWWWAuthenticateParser().parseBearer(from: challenge.headers)?.error
            if reason?.lowercased() == "insufficient_scope" { throw MCPLoginError.scopeTooNarrow }
            return false
        }
        if let renewing { return try await renewing.value }
        // 晚到的 401:它带的那个令牌别的请求已经换掉了,拿新的重发就行
        if let sent = challenge.sent, let current = header(), sent.header != current { return true }
        let task = Task { try await renew(challenge) }
        renewing = task
        defer { renewing = nil }
        return try await task.value
    }

    private func renew(_ challenge: MCPLoginAuthorizer.Challenge) async throws -> Bool {
        asked(challenge)
        let before: MCPLoginRecord?
        do { before = try store.load(for: server) } catch { throw MCPLoginError.unreadable(error.localizedDescription) }
        let copy = InMemoryTokenStorage()
        if let before { copy.save(before.token) }
        // SDK 先试续期,不成再走这个口子、然后才是注册与开授权页:在这里停下
        let configuration = OAuthConfiguration(
            grantType: .authorizationCode, authentication: .none(clientID: before?.clientID ?? ""),
            endpointOverrides: .init(tokenEndpoint: before?.tokenEndpoint), clientName: clientName,
            accessTokenProvider: { _, _ in throw MCPLoginError.required(lapsed: before != nil) }
        )
        let authorizer = OAuthAuthorizer(configuration: tune(configuration), tokenStorage: copy, scopeSelector: GrantedScopes())
        do {
            _ = try await authorizer.handleChallenge(statusCode: 401, headers: challenge.headers, endpoint: challenge.endpoint,
                                                     session: challenge.session)
        } catch let error as MCPLoginError {
            // 授权服务明说续期令牌不认了(或根本没有):这条登录没用了
            if before != nil, isStill(before) { try? store.delete(for: server) }
            throw error
        } catch {
            guard before != nil else { throw MCPLoginError(error) }
            throw MCPLoginError.renewalFailed(MCPLoginError(error).localizedDescription)
        }
        guard let before, let token = copy.load() else { return false }
        // 续的这会儿用户退出登录或重新登录了:别把旧的写回去
        if isStill(before) { try put(MCPLoginRecord(token, from: before.tokenEndpoint, replacing: before)) }
        return true
    }

    private func isStill(_ record: MCPLoginRecord?) -> Bool { (try? store.load(for: server)) == record }
}

/// 续期时不写要哪些权限,就是照当初批准的续(RFC 6749 第 6 节)。SDK 默认按 server 列的全部去要,
/// 当初批得少的,守规矩的授权服务会拒,看着就像登录失效了
private struct GrantedScopes: OAuthScopeSelecting {
    private let standard = DefaultOAuthScopeSelector()
    func selectScopes(challengeScope _: String?, scopesSupported _: [String]?) -> Set<String>? { nil }
    func parseScopeString(_ scope: String) -> Set<String> { standard.parseScopeString(scope) }
    func serialize(_ scopes: Set<String>) -> String? { standard.serialize(scopes) }
}

/// 各 server 的登录,一个 server 一份:重新加载前后的两条连接用的是同一份,不会各续各的
final class MCPLogins: Sendable {
    private let make: (@Sendable (MCPServerConfig) -> MCPLoginKeeper)?
    private let keepers = Mutex<[String: MCPLoginKeeper]>([:])

    /// store 为 nil:没接钥匙串,谁都不能登录
    init(store: (any MCPLoginStoring)?, clientName: String, tune: @escaping @Sendable (OAuthConfiguration) -> OAuthConfiguration) {
        guard let store else { make = nil; return }
        make = { MCPLoginKeeper(server: $0, store: store, clientName: clientName, tune: tune) }
    }

    /// 本地 server、自己写了 Authorization 的没有
    func keeper(for server: MCPServerConfig) -> MCPLoginKeeper? {
        guard let make, let origin = server.loginOrigin else { return nil }
        return keepers.withLock { keepers in
            let key = "\(server.name) \(origin)"
            if let known = keepers[key] { return known }
            let keeper = make(server)
            keepers[key] = keeper
            return keeper
        }
    }
}

extension MCPServerConfig {
    /// 地址的来源:协议、主机、端口都写全
    public static func origin(of url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        return "\(scheme)://\((url.host ?? "").lowercased()):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    /// 能走网页登录的,它的地址来源;本地 server、配置里自己写了 Authorization 头的为 nil(照旧用写的那个)
    public var loginOrigin: String? {
        guard case .http(let url, let headers) = transport, !headers.keys.contains(where: { $0.lowercased() == "authorization" })
        else { return nil }
        return Self.origin(of: url)
    }
}

/// 交给 SDK 传输的:带什么令牌、碰上 401 / 403 怎么办。agent 用工具与用户登录各给一套做法
final class MCPLoginAuthorizer: HTTPClientAuthorizer {
    struct Challenge: Sendable {
        let status: Int
        let headers: [String: String]
        let endpoint: URL
        let session: URLSession
        /// 回 401 的那个请求带了什么;nil = 不知道
        let sent: Sent?
    }

    /// 一次请求带出去的 Authorization。SDK 报 401 时不说是哪个请求的,靠任务带着它对上
    final class Sent: Sendable {
        private let value = Mutex<String?>(nil)
        var header: String? { value.withLock { $0 } }
        func note(_ header: String?) { value.withLock { $0 = header } }
    }

    @TaskLocal private static var sent: Sent?

    /// 换过一次令牌还是 401 就不再试
    let maxAuthorizationAttempts = 2
    private let requestTimeout: TimeInterval
    private let header: @Sendable () -> String?
    private let answer: @Sendable (Challenge) async throws -> Bool
    private let failure = Mutex<MCPLoginError?>(nil)
    private let closed = Mutex(false)

    init(requestTimeout: TimeInterval, header: @escaping @Sendable () -> String?,
         answer: @escaping @Sendable (Challenge) async throws -> Bool) {
        self.requestTimeout = requestTimeout
        self.header = header
        self.answer = answer
    }

    /// 读配置时查过了(https,或本机)。在这里抛错会让本来不用登录的 server 也连不上
    func validateEndpointSecurity(for _: URL) throws {}

    func authorizationHeader(for _: URL) -> String? {
        let header = header()
        Self.sent?.note(header)
        return header
    }

    /// 经带着 authorizer 的连接发一次请求:记住带了什么令牌,失败了认回来。没有登录的连接(nil)照原样发
    static func sending<T>(by authorizer: MCPLoginAuthorizer?, _ request: () async throws -> T) async throws -> T {
        guard let authorizer else { return try await request() }
        do { return try await $sent.withValue(Sent()) { try await request() } } catch { throw authorizer.explain(error) }
    }

    func handleChallenge(statusCode: Int, headers: [String: String], endpoint: URL, operationKey _: String?,
                         session _: URLSession) async throws -> Bool {
        try await settle(status: statusCode, headers: headers, endpoint: endpoint)
    }

    /// 连接要断开了。SDK 不看这个:续期要是还在路上,回来之后它照样重发,断开前没办完的请求会晚一步送到 server
    func close() { closed.withLock { $0 = true } }

    /// 续期与登录都不用传输自己的会话:连接一断 SDK 就把它作废,在途的回包跟着丢——授权服务那边旧的续期令牌已经用掉,
    /// 新的没收到,登录就没了。这里另开一个,做完再关
    func settle(status: Int, headers: [String: String], endpoint: URL) async throws -> Bool {
        let session = URLSession(configuration: SDKConnector.remoteConfiguration(requestTimeout: requestTimeout))
        defer { session.finishTasksAndInvalidate() }
        do {
            let isRenewed = try await answer(Challenge(status: status, headers: headers, endpoint: endpoint, session: session, sent: Self.sent))
            if closed.withLock({ $0 }) { throw CancellationError() }
            return isRenewed
        } catch {
            let known = MCPLoginError(error)
            failure.withLock { $0 = known }
            throw known
        }
    }

    /// SDK 把上面抛的错包成一段文字,这里认回来;server 报的错里抄着令牌的,把令牌去掉
    func explain(_ error: any Error) -> any Error {
        guard let error = error as? MCPError else { return error }
        if case .internalError(let detail?) = error {
            if detail == "Authentication required" { return MCPLoginError.rejected }
            if let known = failure.withLock({ $0 }), detail.hasSuffix(known.localizedDescription) { return known }
        }
        guard let token = header()?.dropFirst("Bearer ".count), error.localizedDescription.contains(token) else { return error }
        return MCPError.internalError(error.localizedDescription.replacingOccurrences(of: token, with: "〔令牌〕"))
    }
}
