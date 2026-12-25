import Foundation
import GRPCCore

/// 每次调用的鉴权拦截器(机制自 herdr 的 AuthServerInterceptor.swift 搬来,按 Vela 契约改):
/// - `authorization` metadata 缺失或常量时间比对不上 → UNAUTHENTICATED,message 前缀 `unauthorized:`。
///   令牌先于来源判断:令牌不对就是 UNAUTHENTICATED,不看来源在哪个网段。
/// - 来源准入:来源地址不在监听地址所在网的网段里 → PERMISSION_DENIED,message 前缀 `not_admitted:`。
///   回环直接放行、跳过 whois。
/// - Tailscale 下的对端校验:对端 IP 非回环时跑 `tailscale whois`:未通过/失败/超时一律拒绝,绝不静默放行。
///   通过的对端按 IP 缓存(同一个监听地址的服务端内不重复跑;失败不缓存,tailscale 恢复即可进)。
///   飞连与局域网下没有可查的,只认「令牌对 + 来源在私网网段」。
/// - 响应不带版本头(herdr 的 x-bridge-version / x-hc-version 已删;Vela 的版本走 `GetVersion`)。
public struct AuthServerInterceptor: ServerInterceptor {
    public struct Config: Sendable {
        public var token: String
        /// 来源准入:按来源地址所在的网段判放不放行(回环放行)。监听地址在哪种网上就配那种网的
        /// (`RemoteNetwork.admission`);必填,没有「不按来源拦」这一档(测试要全放行用测试目标自己的替身)。
        public var admission: any Admission
        /// 对端校验闭包(ip → 放行否;抛错 = whois 命令失败,按 PERMISSION_DENIED 拒)。
        /// 缺省 nil = 这种网没有对端校验(飞连、局域网、回环)。Tailscale 用 ``WhoisVerifier`` 的 `verify`。
        public var peerVerify: (@Sendable (String) async throws -> Bool)?
        /// IP 是否本机(缺省真判定;测试注入恒 false 以强制走对端校验路径)。
        public var isLoopback: @Sendable (String) -> Bool
        /// 通过鉴权后记一笔(规范化的来源地址)。用于「连着的手机」清单;nil = 不记(测试只验拦截器本身)。
        public var onAuthenticated: (@Sendable (String) -> Void)?

        public init(
            token: String,
            admission: any Admission,
            peerVerify: (@Sendable (String) async throws -> Bool)? = nil,
            isLoopback: @escaping @Sendable (String) -> Bool = isLoopbackIP,
            onAuthenticated: (@Sendable (String) -> Void)? = nil
        ) {
            self.token = token
            self.admission = admission
            self.peerVerify = peerVerify
            self.isLoopback = isLoopback
            self.onAuthenticated = onAuthenticated
        }
    }

    private let config: Config
    /// 这份令牌对应的配对记号:过了鉴权的调用带着它往里走(附件只认传它的那份配对)
    private let pairing: String
    private let peerGate = PeerGate()

    public init(config: Config) {
        self.config = config
        pairing = RemoteCaller.pairing(of: config.token)
    }

    public func intercept<Input: Sendable, Output: Sendable>(
        request: StreamingServerRequest<Input>,
        context: ServerContext,
        next:
        @Sendable (
            _ request: StreamingServerRequest<Input>,
            _ context: ServerContext
        ) async throws -> StreamingServerResponse<Output>
    ) async throws -> StreamingServerResponse<Output> {
        guard let presented = request.metadata[stringValues: "authorization"].first(where: { _ in true }) else {
            throw remoteRejection(.unauthorized, detail: "令牌缺失或不对")
        }
        guard constantTimeEqual(presented, config.token) else {
            throw remoteRejection(.unauthorized, detail: "令牌缺失或不对")
        }
        let ip = Self.ip(fromPeer: context.remotePeer)
        try await peerGate.authorize(
            ip: ip,
            admission: config.admission,
            isLoopback: config.isLoopback,
            verify: config.peerVerify
        )
        if let onAuthenticated = config.onAuthenticated {
            onAuthenticated(NetPolicy.canonicalAddress(ip))
        }
        return try await RemoteCaller.$pairing.withValue(pairing) { try await next(request, context) }
    }

    /// 常量时间字符串比较(token / 密钥 / 口令比对用,防时序侧信道;长度差异早退属可接受的泄露面)。
    func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in ab.indices {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }
}

/// 对端的准入与校验。先按来源地址所在的网段判(``Admission``;不放行回 PERMISSION_DENIED,
/// 说法是那种网自己的;哪一档都放行回环),再走这种网自己的对端校验(Tailscale 的 whois;其余几种没有,`verify` 传 nil)。
/// **生命周期 = 一个监听地址的服务端**(每个 `RemoteServer` 一个拦截器实例,非单条连接):
/// tailnet 里撤销某设备权限后,同 IP 在这个服务端重起前仍过第二层校验
/// (令牌每次调用仍验,不是直接放行);要即时收回须换令牌(`rotateToken`)或关掉再打开监听。
actor PeerGate {
    private var verified: Set<String> = []

    func authorize(
        ip: String,
        admission: any Admission,
        isLoopback: @Sendable (String) -> Bool,
        verify: (@Sendable (String) async throws -> Bool)?
    ) async throws {
        guard admission.admits(ip) else {
            throw remoteRejection(.notAdmitted, detail: admission.rejection)
        }
        guard let verify else { return }
        if isLoopback(ip) { return }
        if verified.contains(ip) { return }
        do {
            guard try await verify(ip) else {
                throw remoteRejection(.notAdmitted, detail: "whois 没认出这台设备,拒绝连接")
            }
            verified.insert(ip) // 成功才缓存
        } catch let error as RPCError {
            throw error
        } catch {
            // whois 命令失败或超时(tailscale 不在、子进程挂住):按权限错误拒,绝不静默放行
            throw remoteRejection(.notAdmitted, detail: "whois 校验没跑成,拒绝连接")
        }
    }
}

extension AuthServerInterceptor {
    /// grpc-swift 的 remotePeer 形如 `ipv4:100.64.0.1:52341` / `ipv6:[::ffff:127.0.0.1]:9` /
    /// `unix:/path` / `<unknown>`;取裸 IP(其余原样返回,交给准入/whois 拒,fail-closed)。
    public static func ip(fromPeer peer: String) -> String {
        if peer.hasPrefix("ipv4:") {
            let rest = peer.dropFirst("ipv4:".count)
            if let colon = rest.lastIndex(of: ":") {
                return String(rest[rest.startIndex..<colon])
            }
        }
        if peer.hasPrefix("ipv6:") {
            var rest = peer.dropFirst("ipv6:".count)
            if rest.hasPrefix("[") { rest = rest.dropFirst() }
            if let close = rest.firstIndex(of: "]") {
                return String(rest[rest.startIndex..<close])
            }
            if let colon = rest.lastIndex(of: ":") {
                return String(rest[rest.startIndex..<colon])
            }
        }
        return peer
    }
}
