import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridgeProto
import Testing
import TestWaits
@testable import RemoteBridge

/// 推送服务(真服务端 + 真客户端,只绑回环、端口内核分配):首条 snapshot 带最近推的、之后推的逐条到、
/// 两条流各收各的、停机以 stream_cancelled 收尾、没有流不订阅数据源、客户端取消后清掉订阅
@Suite(.timeLimit(.minutes(2)))
@MainActor
struct RemotePushServiceTests {
    /// 数据源的假件:最近推的几张,推的时候叫订阅方
    @MainActor
    final class FakeSource: RemotePushSource {
        var onPost: (@MainActor (Vela_Remote_V1_Push) -> Void)?
        private(set) var recent: [Vela_Remote_V1_Push] = []

        func recentPushes() -> [Vela_Remote_V1_Push] { recent }

        /// 事先留几张(当作之前推的)
        func keep(_ ids: [String]) { recent = ids.map(Self.push) }

        func post(_ id: String) {
            let push = Self.push(id)
            recent.append(push)
            onPost?(push)
        }

        static func push(_ id: String) -> Vela_Remote_V1_Push {
            .with {
                $0.pushID = id
                $0.kind = .scheduleDone
                $0.title = "定时「晨间整理」做完了"
                $0.body = "今天三件事"
                $0.finishedAtMs = 1_000
                $0.turnRowID = 12
            }
        }
    }

    private func makeServer(source: FakeSource, at time: TimeInterval = 1_000_000) async throws -> (RemoteServer, Int, RemotePushService) {
        let service = RemotePushService(source: source, now: { Date(timeIntervalSince1970: time) })
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0,
            services: [service],
            auth: AuthServerInterceptor.Config(token: "test-token", admission: OpenAdmission()))
        return (server, server.port, service)
    }

    private nonisolated func metadata(_ token: String) -> Metadata {
        var metadata = Metadata()
        metadata.addString(token, forKey: "authorization")
        return metadata
    }

    private nonisolated var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        return options
    }

    /// 事件收集箱(转发闭包往里放,测试在主线程上等)
    final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [Vela_Remote_V1_PushEvent] = []
        private let wanted: Int

        init(wanted: Int) { self.wanted = wanted }

        func append(_ event: Vela_Remote_V1_PushEvent) {
            lock.withLock { events.append(event) }
        }

        var count: Int { lock.withLock { events.count } }

        func take() -> [Vela_Remote_V1_PushEvent] { lock.withLock { events } }

        var satisfied: Bool { count >= wanted }
    }

    /// 打开一条推送流,把事件收进箱子,收够 `wanted` 笔就返回(客户端取消 RPC)
    private nonisolated func collect(
        _ pushes: Vela_Remote_V1_PushService.Client<HTTP2ClientTransport.Posix>,
        token: String, into box: EventBox
    ) async throws -> [Vela_Remote_V1_PushEvent] {
        try await pushes.watch(
            request: GRPCCore.ClientRequest(
                message: Vela_Remote_V1_WatchPushesRequest(),
                metadata: metadata(token)),
            options: options
        ) { response in
            for try await event in response.messages {
                box.append(event)
                if box.satisfied { return box.take() }
            }
            return box.take()
        }
    }

    /// 读错误收尾的流:迭代到抛错为止,返回 (状态码, ErrorInfo.reason);流以 OK 收尾返回 nil(不该发生)
    private nonisolated func readUntilError(
        _ pushes: Vela_Remote_V1_PushService.Client<HTTP2ClientTransport.Posix>,
        token: String
    ) async throws -> (RPCError.Code, String)? {
        try await pushes.watch(
            request: GRPCCore.ClientRequest(
                message: Vela_Remote_V1_WatchPushesRequest(),
                metadata: metadata(token)),
            options: options
        ) { response in
            do {
                for try await _ in response.messages {}
                return nil // OK 收尾
            } catch let error as RPCError {
                var reason = String(error.message.prefix(while: { $0 != ":" }))
                if let status = try? error.unpackGoogleRPCStatus(),
                   let info = status.details.compactMap(\.errorInfo).first {
                    reason = info.reason
                }
                return (error.code, reason)
            }
        }
    }

    private nonisolated func withClient<R: Sendable>(
        port: Int, token: String,
        _ body: @Sendable (Vela_Remote_V1_PushService.Client<HTTP2ClientTransport.Posix>) async throws -> R
    ) async throws -> R {
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            try await body(Vela_Remote_V1_PushService.Client(wrapping: client))
        }
    }

    // MARK: -

    @Test("首条是 snapshot:最近推的按先后,带 server_time_ms;之后推的逐条到;两条流各收各的")
    func snapshotThenPostsArrive() async throws {
        let source = FakeSource()
        source.keep(["old-1", "old-2"])
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let first = EventBox(wanted: 2)
        let second = EventBox(wanted: 2)

        async let firstRun = try withClient(port: port, token: token) { pushes in
            try await self.collect(pushes, token: token, into: first)
        }
        #expect(await TestWaits.untilOnMain { first.count >= 1 })
        async let secondRun = try withClient(port: port, token: token) { pushes in
            try await self.collect(pushes, token: token, into: second)
        }
        #expect(await TestWaits.untilOnMain { second.count >= 1 })

        source.post("new-1")
        let one = try await firstRun
        let other = try await secondRun

        for events in [one, other] {
            guard case .snapshot(let snapshot) = try #require(events.first).kind else {
                Issue.record("首条应是 snapshot"); return
            }
            #expect(snapshot.pushes.map(\.pushID) == ["old-1", "old-2"])
            #expect(events.first?.serverTimeMs == 1_000_000_000)
        }
        guard case .posted(let posted) = try #require(one.last).kind else {
            Issue.record("新推的应以 posted 到"); return
        }
        #expect(posted.pushID == "new-1")
        #expect(one.count == 2 && other.count == 2)
    }

    @Test("停机收尾:shutdown() 让在途的流以 UNAVAILABLE + stream_cancelled 收尾,幂等;之后不再订阅数据源")
    func shutdownEndsOpenStreams() async throws {
        let source = FakeSource()
        #expect(source.onPost == nil) // 没有流:不订阅
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        async let outcome = try withClient(port: port, token: token) { pushes in
            try await self.readUntilError(pushes, token: token)
        }
        #expect(await TestWaits.untilOnMain { service.hasOpenStreams && source.onPost != nil })
        service.shutdown()
        let ended = try await outcome
        let (code, reason) = try #require(ended, "停机后流应以错误收尾,不以 OK")
        #expect(code == .unavailable)
        #expect(reason == "stream_cancelled")
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams && source.onPost == nil })
        service.shutdown() // 幂等
    }

    @Test("客户端取消后服务端清掉这条流,不再订阅数据源;之后推的不发给谁,也不崩")
    func clientCancelReleasesStream() async throws {
        let source = FakeSource()
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let box = EventBox(wanted: 1)
        _ = try await withClient(port: port, token: token) { pushes in
            try await self.collect(pushes, token: token, into: box) // 收够就返回 = 客户端取消
        }
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams && source.onPost == nil })
        source.post("later") // 没有订阅方:只记进最近推的
        #expect(source.recentPushes().map(\.pushID) == ["later"])
    }
}
