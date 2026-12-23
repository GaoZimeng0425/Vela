import Foundation
import MCP
import Synchronization

extension SDKConnector {
    /// 用户点了「登录」:开浏览器授权、换令牌,再拿它握一次手,确认 server 真的认。
    /// 回调端口从头开到尾就这一段;不论怎么结束,返回之前都关掉
    func logIn(to server: MCPServerConfig, keeper: MCPLoginKeeper, open: @escaping @Sendable (URL) async -> Bool,
               within limit: Duration) async throws -> MCPLoginRecord {
        guard case .http(let url, _) = server.transport else { throw MCPLoginError.notAsked }
        let callback = try await LoopbackCallback.listen()
        defer { callback.close() }
        let trip = BrowserTrip(callback: callback, open: open)
        let tokens = InMemoryTokenStorage()
        let configuration = OAuthConfiguration(
            grantType: .authorizationCode, authentication: .none(clientID: ""), authorizationRedirectURI: callback.url,
            clientName: clientName, accessTokenProvider: { context, _ in try trip.discovered(context) }, authorizationDelegate: trip
        )
        let oauth = OAuthAuthorizer(configuration: tuneOAuth(configuration), tokenStorage: tokens)
        let authorizer = MCPLoginAuthorizer(requestTimeout: requestTimeout, header: { tokens.load().map { "Bearer \($0.value)" } }, answer: { challenge in
            if challenge.status == 401 { await keeper.asked(challenge) }
            return try await trip.run {
                try await oauth.handleChallenge(statusCode: challenge.status, headers: challenge.headers, endpoint: challenge.endpoint,
                                                session: challenge.session)
            }
        })
        let client = Client(name: clientName, version: clientVersion)
        // 不开长连接流:它会和授权同时去读上面那份没上锁的令牌
        let transport = try remoteTransport(for: server, at: url, timeout: .seconds(server.startupSeconds), streaming: false, authorizer: authorizer)
        let asked = await keeper.lastChallenge
        do {
            try await withTimeout({
                _ = try await client.connect(transport: transport)
                // 有的 server 握手不要令牌、调工具才要:照它上次要登录时说的走一遍
                if tokens.load() == nil, let asked {
                    _ = try await authorizer.settle(status: 401, headers: asked, endpoint: url)
                }
            }, within: limit)
        } catch {
            trip.abandon()
            authorizer.close()
            await client.disconnect()
            throw MCPLoginError(authorizer.explain(error))
        }
        await client.disconnect()
        await keeper.connected()
        guard let token = tokens.load(), let endpoint = trip.tokenEndpoint else { throw MCPLoginError.notAsked }
        return MCPLoginRecord(token, from: endpoint)
    }
}

/// 一次登录走到哪了:要人动手的那一步(打开授权页,等它跳回来),与中途收场
private final class BrowserTrip: OAuthAuthorizationDelegate {
    private struct Progress {
        var issuer: URL?
        var isOver = false
        var work: Task<Bool, any Error>?
    }

    private let callback: LoopbackCallback
    private let open: @Sendable (URL) async -> Bool
    private let progress = Mutex(Progress())

    init(callback: LoopbackCallback, open: @escaping @Sendable (URL) async -> Bool) {
        self.callback = callback
        self.open = open
    }

    /// 发令牌的地址
    var tokenEndpoint: URL? { progress.withLock { $0.issuer } }

    /// 找授权服务、注册、授权、换令牌都在这个任务里做。SDK 另起任务发请求,外面的取消传不进去,收场时要自己叫停
    func run(_ steps: @escaping @Sendable () async throws -> Bool) async throws -> Bool {
        let work = Task(operation: steps)
        let isOver = progress.withLock { progress in
            progress.work = work
            return progress.isOver
        }
        if isOver { work.cancel() }
        return try await work.value
    }

    /// 取消了,或到时限了。只叫停,登录的会话等它停下才关(`settle`):先作废会话的话,SDK 一个地址失败了会接着试下一个,
    /// 在作废的会话上再发请求,系统直接抛异常、整个 app 退出(实测)
    func abandon() {
        progress.withLock { progress in
            progress.isOver = true
            return progress.work
        }?.cancel()
    }

    /// 授权服务找到了、还没注册。走不下去的到此为止,不白开一次浏览器;返回 nil 就接着走
    func discovered(_ context: OAuthConfiguration.AccessTokenProviderContext) throws -> String? {
        // 授权过一次又来:令牌换到了 server 却不认,不再开第二回
        guard tokenEndpoint == nil else { throw MCPLoginError.rejected }
        guard context.registrationEndpoint != nil else { throw MCPLoginError.registrationUnsupported }
        guard let endpoint = context.tokenEndpoint else { throw MCPLoginError.failed("授权服务没说在哪里换令牌") }
        progress.withLock { $0.issuer = endpoint }
        return nil
    }

    func presentAuthorizationURL(_ url: URL) async throws -> URL {
        // 收场恰好落在注册刚回来、还没开浏览器的时候,叫停不一定赶得上:开之前再看一眼
        guard !progress.withLock({ $0.isOver }) else { throw CancellationError() }
        guard await open(url) else { throw MCPLoginError.browserNotOpened }
        let arrived = try await callback.wait()
        let answer = Self.query(of: arrived)
        // 只有 state 对得上才信它说的「拒绝」;对不上的原样交回去,由 SDK 报
        if let reason = answer["error"], answer["state"] == Self.query(of: url)["state"] {
            throw reason == "access_denied" ? MCPLoginError.denied : .failed("授权页回了错误" + MCPLoginError.safeCode(reason))
        }
        return arrived
    }

    private static func query(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
}
