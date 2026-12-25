import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridgeProto
import Testing
import TestWaits
@testable import RemoteBridge

/// 放行服务(真服务端 + 真客户端,只绑回环、端口内核分配):首条 snapshot、挂出与结束按序号逐条到、
/// 两条流各收各的、日志翻出去 stream_cancelled 收尾、停机收尾、不以 OK 收尾、Answer 的四种结果、
/// 答了之后流上出 resolved、没有流不订阅数据源(时间注入,server_time_ms 随表走)。
@Suite(.timeLimit(.minutes(2)))
@MainActor
struct RemoteApprovalServiceTests {
    // MARK: - 造件

    /// 数据源的假件:一份可改的日志与在等的表,变化时叫订阅方
    @MainActor
    final class FakeSource: RemoteApprovalSource {
        var onChange: (@MainActor () -> Void)?
        /// 事件日志(序号连续,1 起)
        private(set) var log: [RemoteApprovalEvent] = []
        /// snapshot 现在给出的在等的表(挂出加、结束减)
        var pending: [Vela_Remote_V1_ApprovalRequest] = []
        /// 按编号答:决定记下来,结果由测试设定
        private(set) var answered: [(String, RemoteApprovalDecision)] = []
        var answerResult: RemoteAnswerOutcome = .answered

        func snapshot() -> RemoteApprovalSnapshot {
            RemoteApprovalSnapshot(pending: pending, sequence: log.last?.sequence ?? 0)
        }

        /// 记一条事件并叫订阅方(挂出或结束)
        func record(_ kind: RemoteApprovalEvent.Kind) {
            log.append(RemoteApprovalEvent(sequence: UInt64(log.count + 1), kind: kind))
            onChange?()
        }

        /// 翻出去:日志只留最新的一段(照真适配器的样子),客户端要的那一段已经不在了。
        /// 叫一次订阅方,让服务来问增量
        func rotate() {
            log = [RemoteApprovalEvent(sequence: 5, kind: .pending(.with { $0.requestID = "r-9" }))]
            onChange?()
        }

        func events(after sequence: UInt64) -> [RemoteApprovalEvent]? {
            guard let first = log.first else { return [] }
            guard first.sequence <= sequence + 1 else { return nil }
            return log.filter { $0.sequence > sequence }
        }

        func answer(requestID: String, decision: RemoteApprovalDecision) -> RemoteAnswerOutcome {
            answered.append((requestID, decision))
            return answerResult
        }
    }

    private func makeServer(source: FakeSource, clock: TestClock? = nil) async throws -> (RemoteServer, Int, RemoteApprovalService) {
        let now: @Sendable () -> Date
        if let clock {
            now = { clock.read }
        } else {
            now = { Date(timeIntervalSince1970: 1_000_000) }
        }
        let service = RemoteApprovalService(source: source, now: now)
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
        private var events: [Vela_Remote_V1_ApprovalEvent] = []
        private let wanted: Int

        init(wanted: Int) { self.wanted = wanted }

        func append(_ event: Vela_Remote_V1_ApprovalEvent) {
            lock.withLock { events.append(event) }
        }

        var count: Int { lock.withLock { events.count } }

        func take() -> [Vela_Remote_V1_ApprovalEvent] {
            lock.withLock { events }
        }

        var satisfied: Bool { count >= wanted }
    }

    /// 打开一条放行流,把事件收进箱子,收够 `wanted` 笔就返回(客户端取消 RPC)
    private nonisolated func collect(
        _ approvals: Vela_Remote_V1_ApprovalService.Client<HTTP2ClientTransport.Posix>,
        token: String, into box: EventBox
    ) async throws -> [Vela_Remote_V1_ApprovalEvent] {
        try await approvals.watch(
            request: GRPCCore.ClientRequest(
                message: Vela_Remote_V1_WatchApprovalsRequest(),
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
        _ approvals: Vela_Remote_V1_ApprovalService.Client<HTTP2ClientTransport.Posix>,
        token: String
    ) async throws -> (RPCError.Code, String)? {
        try await approvals.watch(
            request: GRPCCore.ClientRequest(
                message: Vela_Remote_V1_WatchApprovalsRequest(),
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
        _ body: @Sendable (Vela_Remote_V1_ApprovalService.Client<HTTP2ClientTransport.Posix>) async throws -> R
    ) async throws -> R {
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            try await body(Vela_Remote_V1_ApprovalService.Client(wrapping: client))
        }
    }

    /// 一张在等的放行卡(契约的 ApprovalRequest)
    private nonisolated static func request(_ id: String, task: String = "t-1", command: String = "ls") -> Vela_Remote_V1_ApprovalRequest {
        .with {
            $0.requestID = id
            $0.taskID = task
            $0.taskInstruction = "列目录"
            $0.question = "执行命令?"
            $0.command = command
            $0.alwaysScope = "命令头「ls」"
            $0.createdAtMs = 1_000
            $0.deadlineMs = 2_000
        }
    }

    /// 一条结束的记录
    private nonisolated static func resolved(_ id: String, outcome: Vela_Remote_V1_ApprovalOutcome,
                                             decision: Vela_Remote_V1_ApprovalDecision) -> Vela_Remote_V1_ApprovalResolved {
        .with {
            $0.requestID = id
            $0.taskID = "t-1"
            $0.outcome = outcome
            $0.decision = decision
            $0.text = "已在手机上放行"
        }
    }

    // MARK: - Watch

    @Test("首条是 snapshot:此刻在等的全部(按挂出先后)与 server_time_ms")
    func firstEventIsSnapshot() async throws {
        let source = FakeSource()
        source.pending = [Self.request("r-2"), Self.request("r-1")]
        let clock = TestClock(Date(timeIntervalSince1970: 1_777_777))
        let (server, port, _) = try await makeServer(source: source, clock: clock)
        defer { server.stop() }
        let token = "test-token"

        let events = try await withClient(port: port, token: token) { approvals in
            try await self.collect(approvals, token: token, into: EventBox(wanted: 1))
        }
        #expect(events.count == 1)
        guard case .snapshot(let snapshot) = events[0].kind else {
            Issue.record("首条应是 snapshot"); return
        }
        #expect(snapshot.pending.map(\.requestID) == ["r-2", "r-1"])
        #expect(events[0].serverTimeMs == 1_777_777_000) // 拨过的表,毫秒
    }

    @Test("挂出与结束按序号逐条到,各带 server_time_ms;没有流打开时不订阅数据源")
    func changesArriveInOrder() async throws {
        let source = FakeSource()
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let box = EventBox(wanted: 3)

        // 没流打开:不订阅
        #expect(source.onChange == nil)

        async let received = try withClient(port: port, token: token) { approvals in
            try await self.collect(approvals, token: token, into: box)
        }
        #expect(await TestWaits.untilOnMain { box.count >= 1 })
        #expect(source.onChange != nil) // 流开了才订阅

        source.pending = [Self.request("r-1")]
        source.record(.pending(Self.request("r-1")))
        source.pending = []
        source.record(.resolved(Self.resolved("r-1", outcome: .answered, decision: .allow)))
        source.record(.resolved(Self.resolved("r-1", outcome: .timedOut, decision: .unspecified)))

        #expect(await TestWaits.untilOnMain { box.count >= 3 })
        let events = try await received
        #expect(events.count == 3)
        guard case .pending(let pending) = events[1].kind else {
            Issue.record("第二笔应是 pending"); return
        }
        #expect(pending.requestID == "r-1")
        guard case .resolved(let resolved) = events[2].kind else {
            Issue.record("第三笔应是 resolved"); return
        }
        #expect(resolved.requestID == "r-1" && resolved.outcome == .answered)
        // 尾流清了就不再订阅
        #expect(await TestWaits.untilOnMain { source.onChange == nil })
    }

    @Test("两条流各收各的:各自的 snapshot,之后都跟到同一笔")
    func twoStreamsEachGetTheirOwn() async throws {
        let source = FakeSource()
        source.pending = [Self.request("r-1")]
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let first = EventBox(wanted: 2)
        let second = EventBox(wanted: 2)

        async let firstRun = try withClient(port: port, token: token) { approvals in
            try await self.collect(approvals, token: token, into: first)
        }
        #expect(await TestWaits.untilOnMain { first.count >= 1 })
        async let secondRun = try withClient(port: port, token: token) { approvals in
            try await self.collect(approvals, token: token, into: second)
        }
        #expect(await TestWaits.untilOnMain { second.count >= 1 })

        source.record(.pending(Self.request("r-2")))
        #expect(await TestWaits.untilOnMain { first.count >= 2 && second.count >= 2 })
        let one = try await firstRun
        let other = try await secondRun
        for events in [one, other] {
            guard case .pending(let pending) = events[1].kind else {
                Issue.record("第二笔应是 pending"); return
            }
            #expect(pending.requestID == "r-2")
        }
    }

    @Test("日志翻出去了:流以 UNAVAILABLE + stream_cancelled 收尾(ErrorInfo.reason),不以 OK 收尾")
    func rotatedLogEndsStream() async throws {
        let source = FakeSource()
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        async let outcome = try withClient(port: port, token: token) { approvals in
            try await self.readUntilError(approvals, token: token)
        }
        #expect(await TestWaits.untilOnMain { source.onChange != nil })
        source.rotate()
        let ended = try await outcome
        let (code, reason) = try #require(ended, "流应以错误收尾,不以 OK")
        #expect(code == .unavailable)
        #expect(reason == "stream_cancelled")
    }

    @Test("停机收尾:shutdown() 让在途的流以 UNAVAILABLE + stream_cancelled 收尾,幂等")
    func shutdownEndsOpenStreams() async throws {
        let source = FakeSource()
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        async let outcome = try withClient(port: port, token: token) { approvals in
            try await self.readUntilError(approvals, token: token)
        }
        #expect(await TestWaits.untilOnMain { service.hasOpenStreams })
        service.shutdown()
        let ended = try await outcome
        let (code, reason) = try #require(ended, "停机后流应以错误收尾")
        #expect(code == .unavailable)
        #expect(reason == "stream_cancelled")
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams })
        service.shutdown() // 幂等
    }

    @Test("客户端取消后服务端清掉这条流,不再订阅数据源")
    func clientCancelReleasesStream() async throws {
        let source = FakeSource()
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let box = EventBox(wanted: 1)
        _ = try await withClient(port: port, token: token) { approvals in
            try await self.collect(approvals, token: token, into: box) // 收够就返回 = 客户端取消
        }
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams && source.onChange == nil })
        // 之后源变化不再发给谁,也不崩
        source.record(.pending(Self.request("r-1")))
    }

    // MARK: - Answer

    @Test("Answer:空编号、UNSPECIFIED 拒(INVALID_ARGUMENT bad_request);生效回空回复;没生效 ABORTED(approval_resolved);没范围 FAILED_PRECONDITION(always_not_offered)")
    func answerValidationAndOutcomes() async throws {
        let source = FakeSource()
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        func answer(_ id: String, _ decision: Vela_Remote_V1_ApprovalDecision) async throws -> RPCError? {
            do {
                _ = try await withGRPCClient(
                    transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
                ) { client in
                    let approvals = Vela_Remote_V1_ApprovalService.Client(wrapping: client)
                    _ = try await approvals.answer(
                        request: GRPCCore.ClientRequest(
                            message: .with { $0.requestID = id; $0.decision = decision },
                            metadata: self.metadata(token)),
                        options: self.options)
                }
                return nil
            } catch let error as RPCError {
                return error
            }
        }

        // 空编号、UNSPECIFIED:bad_request
        let bad: [(String, Vela_Remote_V1_ApprovalDecision)] = [("", .allow), ("r-1", .unspecified)]
        for (id, decision) in bad {
            let error = try #require(await answer(id, decision), "应被拒")
            #expect(error.code == .invalidArgument)
            #expect(error.message.hasPrefix("bad_request: "))
        }
        #expect(source.answered.isEmpty)

        // 生效:空回复;决定转给了数据源
        source.answerResult = .answered
        do {
            _ = try await answer("r-1", .allow)
        } catch {
            Issue.record("生效应回成功:\(error)")
        }
        #expect(source.answered.count == 1)
        #expect(source.answered.first?.0 == "r-1" && source.answered.first?.1 == .allow)

        // 没生效(已结束或编号不认识):ABORTED approval_resolved
        source.answerResult = .notPending
        let aborted = try #require(await answer("r-1", .deny), "应被拒")
        #expect(aborted.code == .aborted)
        #expect(aborted.message.hasPrefix("approval_resolved: "))

        // 「始终允许」而这张卡没有可记的范围:FAILED_PRECONDITION always_not_offered
        source.answerResult = .alwaysNotOffered
        let precondition = try #require(await answer("r-1", .always), "应被拒")
        #expect(precondition.code == .failedPrecondition)
        #expect(precondition.message.hasPrefix("always_not_offered: "))
        #expect(source.answered.count == 3) // 空编号与 UNSPECIFIED 在进数据源之前就被拒了

        // 「本次一直同意」转给数据源;这张卡给不了:FAILED_PRECONDITION conversation_not_offered
        source.answerResult = .conversationNotOffered
        let refused = try #require(await answer("r-1", .allowConversation), "应被拒")
        #expect(refused.code == .failedPrecondition)
        #expect(refused.message.hasPrefix("conversation_not_offered: "))
        #expect(source.answered.last?.1 == .conversation)
    }

    @Test("答了之后流上出 resolved:决定与文案随增量走")
    func answerPushesResolved() async throws {
        let source = FakeSource()
        source.pending = [Self.request("r-1")]
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let box = EventBox(wanted: 2)

        async let received = try withClient(port: port, token: token) { approvals in
            try await self.collect(approvals, token: token, into: box)
        }
        #expect(await TestWaits.untilOnMain { box.count >= 1 })
        // 手机答了一笔:数据源记结束、推 resolved(真适配器里这段发生在 Answer 的同一拍)
        source.answerResult = .answered
        _ = source.answer(requestID: "r-1", decision: .allow)
        source.pending = []
        source.record(.resolved(Self.resolved("r-1", outcome: .answered, decision: .allow)))

        #expect(await TestWaits.untilOnMain { box.count >= 2 })
        let events = try await received
        guard case .snapshot = events[0].kind else { Issue.record("首条应是 snapshot"); return }
        guard case .resolved(let resolved) = events[1].kind else {
            Issue.record("第二笔应是 resolved"); return
        }
        #expect(resolved.requestID == "r-1" && resolved.outcome == .answered && resolved.decision == .allow)
        #expect(resolved.text == "已在手机上放行")
    }
}
