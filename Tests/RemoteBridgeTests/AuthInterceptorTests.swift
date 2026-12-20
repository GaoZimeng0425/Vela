import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridge
import RemoteBridgeProto
import Testing

@testable import RemoteBridge

/// 鉴权拦截器——令牌/准入语义(错/无 token → UNAUTHENTICATED 前缀 `unauthorized:`,
/// 来源不在网段/whois 没过 → PERMISSION_DENIED 前缀 `not_admitted:`,回环放行),最高 seam 上钉住。
/// 自 herdr 的 AuthInterceptorTests 移植:错误按 Vela 契约带前缀与 ErrorInfo,版本回传头已删。
@Suite(.timeLimit(.minutes(1)))
struct AuthInterceptorTests {

    /// grpc remotePeer 串 → 裸 IP 的解析形状(格式演进时这里先红)。
    @Test func peerStringParsing() {
        #expect(AuthServerInterceptor.ip(fromPeer: "ipv4:100.64.0.1:52341") == "100.64.0.1")
        #expect(AuthServerInterceptor.ip(fromPeer: "ipv6:[::1]:9") == "::1")
        #expect(AuthServerInterceptor.ip(fromPeer: "ipv6:[::ffff:127.0.0.1]:51") == "::ffff:127.0.0.1")
        #expect(AuthServerInterceptor.ip(fromPeer: "ipv6:fe80::1:9") == "fe80::1")
        // 不认识的形状原样返回 → 交给准入/whois 拒(fail-closed)
        #expect(AuthServerInterceptor.ip(fromPeer: "unix:/tmp/sock") == "unix:/tmp/sock")
        #expect(AuthServerInterceptor.ip(fromPeer: "<unknown>") == "<unknown>")
    }

    var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        return options
    }

    func versionRequest(token: String?) -> GRPCCore.ClientRequest<Vela_Remote_V1_GetVersionRequest> {
        var metadata = Metadata()
        if let token { metadata.addString(token, forKey: "authorization") }
        return GRPCCore.ClientRequest(message: Vela_Remote_V1_GetVersionRequest(), metadata: metadata)
    }

    /// 起带鉴权的回环服务端 + 客户端跑 body。准入缺省用测试的全放行替身(来源由 SimulatedSource 另给);peerVerify 传 nil 时只验令牌。
    func withAuthedServer<R: Sendable>(
        admission: any Admission = OpenAdmission(),
        peerVerify: (@Sendable (String) async throws -> Bool)? = nil,
        isLoopback: @escaping @Sendable (String) -> Bool = isLoopbackIP,
        _ body: @Sendable (GRPCClient<HTTP2ClientTransport.Posix>) async throws -> R
    ) async throws -> R {
        let config = AuthServerInterceptor.Config(
            token: "secret-token", admission: admission, peerVerify: peerVerify, isLoopback: isLoopback)
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0,
            services: [RemoteMetaService(version: AppVersion(version: "0.2.0", build: "42"))],
            auth: config)
        do {
            let result = try await withGRPCClient(
                transport: .http2NIOPosix(
                    target: .ipv4(address: server.host, port: server.port),
                    transportSecurity: .plaintext
                )
            ) { client in
                try await body(client)
            }
            server.stop()
            return result
        } catch {
            server.stop()
            throw error
        }
    }

    func meta(_ client: GRPCClient<HTTP2ClientTransport.Posix>) -> Vela_Remote_V1_MetaService.Client<HTTP2ClientTransport.Posix> {
        Vela_Remote_V1_MetaService.Client(wrapping: client)
    }

    @Test func loopbackPeerSkipsVerificationEntirely() async throws {
        // 真判 loopback(默认 isLoopback):对端校验配置了也一次都不跑
        let calls = PeerVerifyCounter()
        try await withAuthedServer(peerVerify: { _ in
            await calls.record()
            return true
        }) { client in
            let reply = try await self.meta(client).getVersion(
                request: self.versionRequest(token: "secret-token"), options: self.options)
            #expect(reply.contract == "vela.remote.v1")
            let n = await calls.n
            #expect(n == 0)
        }
    }

    @Test func missingTokenIsUnauthenticatedWithContractPrefix() async throws {
        try await withAuthedServer { client in
            do {
                _ = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: nil), options: self.options)
                Issue.record("无 token 应被拒")
            } catch let error as RPCError {
                try self.expectContractRejection(error, code: .unauthenticated, reason: "unauthorized")
            }
        }
    }

    @Test func wrongTokenIsUnauthenticatedWithContractPrefix() async throws {
        try await withAuthedServer { client in
            do {
                _ = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "wrong"), options: self.options)
                Issue.record("错 token 应被拒")
            } catch let error as RPCError {
                try self.expectContractRejection(error, code: .unauthenticated, reason: "unauthorized")
            }
        }
    }

    /// 对的 token 在回环上放行;响应不再带 herdr 的版本头(Vela 的版本走 GetVersion)
    @Test func goodTokenOnLoopbackPassesWithoutVersionHeaders() async throws {
        try await withAuthedServer { client in
            let reply = try await self.meta(client).getVersion(
                request: self.versionRequest(token: "secret-token"), options: self.options)
            #expect(reply.appVersion == "0.2.0" && reply.build == "42")
            #expect(reply.contract == "vela.remote.v1" && reply.contractRevision == 1)
        }
    }

    @Test func whoisPassedPeerIsAllowedOnceThenCached() async throws {
        // 强制非 loopback → 走对端校验;两次 RPC 只跑一次校验(按 IP 缓存)
        let calls = PeerVerifyCounter()
        try await withAuthedServer(
            peerVerify: { _ in
                await calls.record()
                return true
            }, isLoopback: { _ in false }
        ) { client in
            for _ in 0..<2 {
                let reply = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "secret-token"), options: self.options)
                #expect(reply.contract == "vela.remote.v1")
            }
            let n = await calls.n
            #expect(n == 1)  // 第二次走缓存
        }
    }

    @Test func whoisRejectedPeerIsPermissionDenied() async throws {
        // 校验未通过(对应 whois 解析出的用户不匹配)→ PERMISSION_DENIED,前缀 not_admitted
        try await withAuthedServer(peerVerify: { _ in false }, isLoopback: { _ in false }) { client in
            do {
                _ = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "secret-token"), options: self.options)
                Issue.record("whois 未通过对端应被拒")
            } catch let error as RPCError {
                try self.expectContractRejection(error, code: .permissionDenied, reason: "not_admitted")
            }
        }
    }

    @Test func whoisFailureIsPermissionDenied() async throws {
        // 校验抛错(对应 tailscale 不在 / whois 命令失败)→ PERMISSION_DENIED,绝不静默放行
        try await withAuthedServer(
            peerVerify: { _ in throw WhoisError(message: "tailscale down") },
            isLoopback: { _ in false }
        ) { client in
            do {
                _ = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "secret-token"), options: self.options)
                Issue.record("whois 失败对端应被拒")
            } catch let error as RPCError {
                try self.expectContractRejection(error, code: .permissionDenied, reason: "not_admitted")
            }
        }
    }

    // MARK: - 准入:先按来源地址所在的网段判,再走这种网自己的对端校验

    /// 飞连/局域网:来源在私网网段、令牌对 → 放行
    @Test func feilianAdmitsAPrivateSourceWithAGoodToken() async throws {
        try await withAuthedServer(admission: SimulatedSource("192.168.56.187", on: .feilian)) { client in
            let reply = try await self.meta(client).getVersion(
                request: self.versionRequest(token: "secret-token"), options: self.options)
            #expect(reply.contract == "vela.remote.v1")
        }
    }

    /// 令牌先于来源:令牌不对就是 UNAUTHENTICATED,不看来源在哪个网段
    @Test func aWrongTokenIsUnauthenticatedBeforeTheSourceIsJudged() async throws {
        try await withAuthedServer(admission: SimulatedSource("192.168.56.187", on: .feilian)) { client in
            do {
                _ = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "wrong"), options: self.options)
                Issue.record("错 token 应被拒")
            } catch let error as RPCError {
                try self.expectContractRejection(error, code: .unauthenticated, reason: "unauthorized")
            }
        }
    }

    /// 两档互斥:当前是飞连,来源在 Tailscale 网段 → 拒,说法是飞连的
    @Test func feilianRejectsASourceFromTheTailscaleRange() async throws {
        try await withAuthedServer(admission: SimulatedSource("100.64.0.1", on: .feilian)) { client in
            do {
                _ = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "secret-token"), options: self.options)
                Issue.record("Tailscale 网段的来源在飞连下应被拒")
            } catch let error as RPCError {
                try self.expectContractRejection(
                    error, code: .permissionDenied, reason: "not_admitted",
                    message: "not_admitted: 只接受来自飞连或局域网的连接")
            }
        }
    }

    /// 当前是 Tailscale,来源在私网网段 → 准入就拒了,不劳 whois
    @Test func tailscaleRejectsAPrivateSourceWithoutRunningWhois() async throws {
        let calls = PeerVerifyCounter()
        try await withAuthedServer(
            admission: SimulatedSource("192.168.56.187", on: .tailscale),
            peerVerify: { _ in
                await calls.record()
                return true
            },
            isLoopback: { _ in false }
        ) { client in
            do {
                _ = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "secret-token"), options: self.options)
                Issue.record("私网网段的来源在 Tailscale 下应被拒")
            } catch let error as RPCError {
                try self.expectContractRejection(
                    error, code: .permissionDenied, reason: "not_admitted",
                    message: "not_admitted: 只接受来自 Tailscale 网络的连接")
            }
            let n = await calls.n
            #expect(n == 0)
        }
    }

    /// 当前是 Tailscale,来源在它的网段 → 准入放行后照旧过 whois,过了按来源缓存
    @Test func tailscaleRunsWhoisForASourceInItsRangeOnceThenCaches() async throws {
        let calls = PeerVerifyCounter()
        try await withAuthedServer(
            admission: SimulatedSource("100.64.0.1", on: .tailscale),
            peerVerify: { _ in
                await calls.record()
                return true
            },
            isLoopback: { _ in false }
        ) { client in
            for _ in 0..<2 {
                let reply = try await self.meta(client).getVersion(
                    request: self.versionRequest(token: "secret-token"), options: self.options)
                #expect(reply.contract == "vela.remote.v1")
            }
            let n = await calls.n
            #expect(n == 1)
        }
    }

    // MARK: - 断言工具

    /// 契约错误的两半:status message 以前缀开头、冒号后是给人看的原因;
    /// grpc-status-details-bin 里一条 google.rpc.Status,details 里一条 ErrorInfo{reason = 前缀, domain = "vela.remote.v1"}
    func expectContractRejection(
        _ error: RPCError, code: RPCError.Code, reason: String, message: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        #expect(error.code == code, sourceLocation: sourceLocation)
        #expect(error.message.hasPrefix("\(reason): "), sourceLocation: sourceLocation)
        if let message {
            #expect(error.message == message, sourceLocation: sourceLocation)
        }
        let status = try #require(try error.unpackGoogleRPCStatus(), sourceLocation: sourceLocation)
        #expect(status.code == code, sourceLocation: sourceLocation)
        let info = try #require(status.details.first?.errorInfo, sourceLocation: sourceLocation)
        #expect(info.reason == reason, sourceLocation: sourceLocation)
        #expect(info.domain == "vela.remote.v1", sourceLocation: sourceLocation)
    }
}

/// 测试用:不管真来源是哪,一律按「来源是 `address`」判,用的是那种网自己的准入
struct SimulatedSource: Admission {
    let address: String
    let network: RemoteNetwork

    init(_ address: String, on network: RemoteNetwork) {
        self.address = address
        self.network = network
    }

    func admits(_ address: String) -> Bool { network.admission.admits(self.address) }

    var rejection: String { network.admission.rejection }
}

/// 计数器:peerVerify 闭包到底跑了几次。
actor PeerVerifyCounter {
    private(set) var n = 0
    func record() { n += 1 }
}
