import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2

/// Mac 侧 gRPC 服务端(herdr 的 BridgeServer,搬来后业务不再写死在参数里,改成「服务清单 + 拦截器配置」):
/// 明文 h2c(Tailscale / 飞连 / 局域网链路已有或接受的加密前提,ADR-0036 第 3.6 节)+ keepalive 参数。
/// 每个可连地址各起一个,不绑 0.0.0.0。
/// 常开流的服务要实现的停机口(ADR-0036 实施记录第 7 条留给这一步的 ⑤):优雅停机只关监听、
/// 不断开已经连着的连接,常开的流不会被它结束——所以 ``RemoteServer/stop()`` 先逐个 ``shutdown()``
/// 让在途的流以 UNAVAILABLE(stream_cancelled) 收尾,再关监听。实现必须幂等
protocol RemoteServiceLifecycle: Sendable {
    /// 停机收尾:在途的流以 UNAVAILABLE 收尾,订阅清掉;再调一次无妨
    func shutdown()

    /// 现在有效的是哪份配对(``RemoteCaller/pairing(of:)``),换令牌、开关监听时由 ``RemoteBridge`` 告诉;nil = 没在听。
    /// 按配对记账的服务才要管:旧配对的调用可能在换完令牌之后才走到服务里。幂等
    func pairingChanged(to pairing: String?)
}

extension RemoteServiceLifecycle {
    func pairingChanged(to pairing: String?) {}
}

public struct RemoteServer: Sendable {
    /// 监听与 keepalive 参数。默认值对齐 herdr 实测调参:
    /// 服务端 PING 周期 30s、超时 20s;手机客户端 keepalive 15s,
    /// 故允许无调用 PING 且最小间隔 10s(否则客户端空闲 PING 会被判违规断连)。
    /// 收方向(手机→Mac)最大消息 32 MiB(契约 common.proto 文件头);发送方向的上限由各客户端自己的收向配置决定。
    public struct Keepalive: Sendable {
        /// 服务端 PING 周期(读空闲后)。
        public var pingInterval: Duration
        /// PING 无响应的判死超时。注意 grpc-swift-2 的实现是「判死 → GOAWAY + 等对端
        /// ACK 关停 PING」——黑洞对端回不了 ACK,**不会硬关 TCP**(库源码核实:
        /// keepalive timeout / maxIdle / maxAge 三条超时路径全部走 graceful,唯一
        /// 硬关是 too_many_pings 的 enhance-your-calm)。残留代价与兜底见 herdr 05 票工单。
        public var pingTimeout: Duration
        /// 允许客户端无调用 PING 的最小间隔(低于此计 strike;手机端 15s keepalive
        /// 因此配 10s 放宽,不触发断连 churn——herdr 验收有正反两条测试钉住)。
        public var minClientPingInterval: Duration
        /// 无打开流的连接的空闲回收时限(连接建立/最后一个流关闭起算;打开流即取消,
        /// 手机端 Watch 流常开不受影响)。同样只走 graceful:对会回 ACK 的正常空闲
        /// 连接完成回收;黑洞连接不硬关(TCP 兜底)。
        public var maxIdleTime: Duration?

        public init(
            pingInterval: Duration = .seconds(30),
            pingTimeout: Duration = .seconds(20),
            minClientPingInterval: Duration = .seconds(10),
            maxIdleTime: Duration? = .seconds(60)
        ) {
            self.pingInterval = pingInterval
            self.pingTimeout = pingTimeout
            self.minClientPingInterval = minClientPingInterval
            self.maxIdleTime = maxIdleTime
        }
    }

    /// 收方向最大消息字节(契约:两端 32 MiB)
    static let maxRequestPayloadBytes = 32 * 1024 * 1024
    /// 一条连接上同时开着的调用。手机只用一条连接,平时是三条常开的流(对话、任务、放行),
    /// 忙的时候再加上传 3、缩略图 16、几个一问一答的,不到 30;100 是 RFC 9113 建议的下限。超出的在客户端排队,不会报错
    static let maxConcurrentStreams = 100
    /// 起 server 与等监听地址的整体重试次数(照 herdr BridgeServer.start 的 5 次)
    static let startAttempts = 5

    public let host: String
    public let port: Int

    private let transport: HTTP2ServerTransport.Posix
    private let serveTask: Task<Void, Error>
    /// 服务清单里实现了 ``RemoteServiceLifecycle`` 的:停机先逐个收尾再关监听
    private let lifecycles: [any RemoteServiceLifecycle]
    /// stop() 幂等的记号(关监听、收尾都只做一遍)
    private let stopState = StopState()

    /// 起服务端并等监听地址就绪(port=0 时由内核分配)。
    /// services:要注册的服务清单(这层不认识任何具体业务);不认识的调用得 UNIMPLEMENTED。
    /// auth:每次调用的鉴权与准入拦截器的配置;必带,没有「不鉴权」的服务端
    /// (测试只验传输时用测试目标自己的全放行准入)。
    /// herdr 09 票:两段满载竞态都收进这里——①serve 是分离 Task,其启动可晚于地址查询
    /// (Vela 补:失败的那一次要先关监听再拆任务,只取消任务关不掉已经 bind 上的监听)
    /// (曾 1/20 抛 serverIsStopped);②同端口重启时旧 listener 的释放滞后于
    /// graceful shutdown(bind 一次 EADDRINUSE 即 serve 死掉,对着空转重试无效)。
    /// 修法=失败整体重建 transport/server(有界 5 次×~1s),生产「停止→启动」同吃这个健壮性。
    public static func start(
        host: String,
        port: Int,
        services: [any RegistrableRPCService],
        auth: AuthServerInterceptor.Config
    ) async throws -> RemoteServer {
        let keepalive = Keepalive()
        for attempt in 0..<startAttempts {
            let transport = HTTP2ServerTransport.Posix(
                address: .ipv4(host: host, port: port),
                transportSecurity: .plaintext,
                config: .defaults { transportConfig in
                    transportConfig.connection.keepalive = .init(
                        time: keepalive.pingInterval,
                        timeout: keepalive.pingTimeout,
                        clientBehavior: .init(
                            minPingIntervalWithoutCalls: keepalive.minClientPingInterval,
                            allowWithoutCalls: true
                        )
                    )
                    transportConfig.connection.maxIdleTime = keepalive.maxIdleTime
                    transportConfig.http2.maxConcurrentStreams = Self.maxConcurrentStreams
                    transportConfig.rpc.maxRequestPayloadSize = Self.maxRequestPayloadBytes
                }
            )
            let server = GRPCServer(
                transport: transport,
                services: services,
                interceptors: [AuthServerInterceptor(config: auth)]
            )
            let serveTask = Task { try await server.serve() }
            for _ in 0..<50 { // 每次尝试 ~1s 等监听就绪
                if let address = try? await server.listeningAddress, let ipv4 = address.ipv4 {
                    return RemoteServer(
                        host: ipv4.host,
                        port: ipv4.port,
                        transport: transport,
                        serveTask: serveTask,
                        lifecycles: services.compactMap { $0 as? any RemoteServiceLifecycle }
                    )
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            // 本尝试失败(bind 被拒 / 没等到监听地址):先关监听,再拆任务、换下一轮。
            // 只取消任务关不掉已经 bind 上的监听(grpc-swift-2 的 serve() 不处理取消):bind 成功只是没及时拿到地址的那一个
            // 会一直占着端口,后面的尝试全撞它,状态报「起不来」而其实有个服务端在听
            transport.beginGracefulShutdown()
            serveTask.cancel()
            if attempt < Self.startAttempts - 1 { try? await Task.sleep(for: .milliseconds(250)) }
        }
        throw RPCError(
            code: .internalError, message: "遥控服务端没拿到监听地址(serve 失败?端口被占?)")
    }

    private init(
        host: String,
        port: Int,
        transport: HTTP2ServerTransport.Posix,
        serveTask: Task<Void, Error>,
        lifecycles: [any RemoteServiceLifecycle]
    ) {
        self.host = host
        self.port = port
        self.transport = transport
        self.serveTask = serveTask
        self.lifecycles = lifecycles
    }

    /// 停机(幂等):先逐个让常开的流收尾(在途的流式调用以 UNAVAILABLE(stream_cancelled) 结束,
    /// 手机的流会跟着收尾并重开),再关监听(新连接被拒)。不等 serve() 返回——连接上若仍有
    /// 未收尾的流式 handler,serve 不会结束,死等会挂死 teardown;
    /// 残留连接由进程退出回收(桌面 app 的服务端本就随进程走)。
    public func stop() {
        guard stopState.markStopped() else { return }
        for lifecycle in lifecycles { lifecycle.shutdown() }
        transport.beginGracefulShutdown()
    }
}

/// stop() 只做一遍的记号:多路停机(关开关、换令牌、重听)都会走到
private final class StopState: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    /// 第一次返回 true,之后 false
    func markStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopped { return false }
        stopped = true
        return true
    }
}
