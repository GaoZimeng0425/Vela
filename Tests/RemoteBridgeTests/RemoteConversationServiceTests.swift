import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridgeProto
import Testing
import TestWaits
@testable import RemoteBridge

/// 对话服务(真服务端 + 真客户端,只绑回环、端口内核分配):首条 snapshot、源变化按序到达、
/// 代变了 conversation_switched 收尾、停机 stream_cancelled 收尾、客户端取消清流、History 的
/// cursor_expired、Send 的校验与去重(时间注入)、Stop 幂等。
@Suite(.timeLimit(.minutes(5)))
@MainActor
struct RemoteConversationServiceTests {
    // MARK: - 造件

    /// 数据源的假件:一份可改的整份,变化时叫订阅方
    @MainActor
    final class FakeSource: RemoteConversationSource {
        var current: RemoteConversation
        var onChange: (@MainActor () -> Void)?
        private(set) var sent: [String] = []
        /// 每一句带的附件;`failsToSend`:没收成(附件没挪成之类)
        private(set) var files: [[RemoteStoredAttachment]] = []
        var failsToSend = false
        private(set) var stopCount = 0

        init(_ current: RemoteConversation) {
            self.current = current
        }

        func snapshot() -> RemoteConversation { current }

        /// 改一份并通知(变化经适配器合并到下一拍,假件同步叫)
        func change(_ transform: @MainActor (inout RemoteConversation) -> Void) {
            transform(&current)
            onChange?()
        }

        func send(text: String, attachments: [RemoteStoredAttachment]) throws {
            if failsToSend { throw CocoaError(.fileWriteUnknown) }
            sent.append(text)
            files.append(attachments)
        }

        func stop() { stopCount += 1 }
    }

    private nonisolated static func generation(_ conversation: String = "s-1") -> Vela_Remote_V1_Generation {
        .with { $0.conversationID = conversation; $0.bootID = "boot-1" }
    }

    private nonisolated static func userRow(_ id: Int64, _ text: String, turn: Int64 = 0) -> Vela_Remote_V1_Row {
        .with {
            $0.id = id
            $0.user.text = text
            $0.user.source = .phone
            $0.user.sourceLabel = "手机"
            $0.grouping.placement = turn == 0 ? .loose : .shown
            $0.grouping.turnID = turn
        }
    }

    /// 起一个只绑回环的对话服务端(端口内核分配,鉴权用固定令牌 + 全放行准入)
    private func makeServer(source: FakeSource, clock: TestClock? = nil) async throws -> (RemoteServer, Int, RemoteConversationService) {
        let now: @Sendable () -> Date
        if let clock {
            now = { clock.read }
        } else {
            now = { Date(timeIntervalSince1970: 0) }
        }
        let service = RemoteConversationService(source: source, now: now)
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
        options.timeout = .seconds(60)
        return options
    }

    /// 事件收集箱(转发闭包往里放,测试在主线程上等)
    final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [Vela_Remote_V1_ConversationEvent] = []
        private let wanted: Int

        init(wanted: Int) { self.wanted = wanted }

        func append(_ event: Vela_Remote_V1_ConversationEvent) {
            lock.withLock { events.append(event) }
        }

        var count: Int { lock.withLock { events.count } }

        /// 读走已收到的;收够了(测试要的前 N 笔)
        func take() -> [Vela_Remote_V1_ConversationEvent] {
            lock.withLock { events }
        }

        var satisfied: Bool { count >= wanted }
    }

    /// 打开一条流,把事件收进箱子,收够 `wanted` 笔就返回(客户端取消 RPC)
    private nonisolated func collect(
        _ conversation: Vela_Remote_V1_ConversationService.Client<HTTP2ClientTransport.Posix>,
        token: String, into box: EventBox, limit: Int32 = 0
    ) async throws -> [Vela_Remote_V1_ConversationEvent] {
        try await conversation.open(
            request: GRPCCore.ClientRequest(
                message: .with { $0.limit = limit },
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
        _ conversation: Vela_Remote_V1_ConversationService.Client<HTTP2ClientTransport.Posix>,
        token: String
    ) async throws -> (RPCError.Code, String)? {
        try await conversation.open(
            request: GRPCCore.ClientRequest(
                message: Vela_Remote_V1_OpenConversationRequest(),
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
        _ body: @Sendable (Vela_Remote_V1_ConversationService.Client<HTTP2ClientTransport.Posix>) async throws -> R
    ) async throws -> R {
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            try await body(Vela_Remote_V1_ConversationService.Client(wrapping: client))
        }
    }

    // MARK: - 首条与增量

    @Test("首条是 snapshot:代、行、more、running、权限档与思考强度(连同选项表)")
    func firstEventIsSnapshot() async throws {
        let source = FakeSource(RemoteConversation(
            rows: [Self.userRow(1, "手机说的一句", turn: 1)], blockStarts: [1], running: true,
            generation: Self.generation(), permissionMode: .autoApprove,
            permissionOptions: [.with { $0.mode = .autoApprove; $0.label = "自动放行" }],
            effort: .high, effortOptions: [.with { $0.effort = .high; $0.label = "高" }]))
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let events = try await withClient(port: port, token: token) { conversation in
            try await self.collect(conversation, token: token, into: EventBox(wanted: 1))
        }
        #expect(events.count == 1)
        guard case .snapshot(let snapshot) = events[0].kind else {
            Issue.record("首条应是 snapshot"); return
        }
        #expect(snapshot.generation == Self.generation())
        #expect(snapshot.rows.map(\.id) == [1])
        #expect(!snapshot.more)
        #expect(snapshot.running)
        #expect(snapshot.permissionMode == .autoApprove)
        #expect(snapshot.permissionModes.map(\.label) == ["自动放行"])
        #expect(snapshot.effort == .high && snapshot.efforts.map(\.label) == ["高"])
        #expect(!snapshot.hasDraft) // 缺省 = 没有草稿
    }

    @Test("源变化后按序到达:落定的回复先 draft_reset 再 added")
    func changesArriveInOrder() async throws {
        let source = FakeSource(RemoteConversation(
            rows: [Self.userRow(1, "问", turn: 1)], blockStarts: [1],
            draft: .with { $0.id = -2; $0.text = "答" }, running: true, generation: Self.generation()))
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let box = EventBox(wanted: 3)

        async let received = try withClient(port: port, token: token) { conversation in
            try await self.collect(conversation, token: token, into: box)
        }
        #expect(await TestWaits.untilOnMain { box.count >= 1 })
        // 同一拍里几样都变:草稿清空、新行到来、不跑了
        source.change { current in
            current.rows = [Self.userRow(1, "问", turn: 1),
                            .with { $0.id = 2; $0.assistant.markdown = "答" }]
            current.rows[1].grouping.placement = .shown
            current.rows[1].grouping.turnID = 1
            current.draft = nil
            current.running = false
        }
        #expect(await TestWaits.untilOnMain { box.count >= 3 })
        let events = try await received
        let kinds = Array(events.map(\.kind))
        guard case .snapshot = kinds[0] else { Issue.record("首条应是 snapshot"); return }
        guard case .draftReset(let reset) = kinds[1] else { Issue.record("第二笔应是 draft_reset"); return }
        #expect(!reset.hasDraft)
        guard case .added(let add) = kinds[2] else { Issue.record("第三笔应是 added"); return }
        #expect(add.row.id == 2 && add.afterID == 1)
    }

    @Test("代变了以 UNAVAILABLE + conversation_switched 收尾(ErrorInfo.reason)")
    func generationChangeEndsStreamWithSwitched() async throws {
        let source = FakeSource(RemoteConversation(rows: [], generation: Self.generation("")))
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        async let outcome = try withClient(port: port, token: token) { conversation in
            try await self.readUntilError(conversation, token: token)
        }
        #expect(await TestWaits.untilOnMain { service.hasOpenStreams })
        // 代从空变成有值:换了一场对话
        source.change { $0.generation = Self.generation("s-2") }
        let ended = try await outcome
        let (code, reason) = try #require(ended, "流应以错误收尾,不以 OK")
        #expect(code == .unavailable)
        #expect(reason == "conversation_switched")
    }

    @Test("服务的停机口:shutdown() 让在途的流以 UNAVAILABLE + stream_cancelled 收尾(ErrorInfo.reason)")
    func shutdownEndsOpenStreams() async throws {
        let source = FakeSource(RemoteConversation(rows: [], generation: Self.generation()))
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        async let outcome = try withClient(port: port, token: token) { conversation in
            try await self.readUntilError(conversation, token: token)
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

    @Test("RemoteServer.stop() 先逐个收尾再关监听:在途的流以 UNAVAILABLE 收尾,服务端不再持有这条流")
    func serverStopEndsOpenStreams() async throws {
        let source = FakeSource(RemoteConversation(rows: [], generation: Self.generation()))
        let (server, port, service) = try await makeServer(source: source)
        let token = "test-token"

        async let outcome = try withClient(port: port, token: token) { conversation in
            try await self.readUntilError(conversation, token: token)
        }
        #expect(await TestWaits.untilOnMain { service.hasOpenStreams })
        server.stop()
        server.stop() // 幂等
        let ended = try await outcome
        let (code, reason) = try #require(ended, "停机后流应以错误收尾,不以 OK")
        #expect(code == .unavailable)
        // 收尾是先 shutdown 再关监听:正常情况下带 stream_cancelled 的详情;
        // 停机与回传有竞态,详情丢了也要是 UNAVAILABLE
        #expect(reason == "stream_cancelled" || reason == "unavailable", "实际 reason:\(reason)")
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams })
    }

    @Test("客户端取消后服务端清掉这条流,不再订阅数据源")
    func clientCancelReleasesStream() async throws {
        let source = FakeSource(RemoteConversation(rows: [], generation: Self.generation()))
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let box = EventBox(wanted: 1)
        _ = try await withClient(port: port, token: token) { conversation in
            try await self.collect(conversation, token: token, into: box) // 收够就返回 = 客户端取消
        }
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams })
        // 流清了,数据源也不再被订阅
        #expect(source.onChange == nil)
        // 之后源变化不再发给谁,也不崩
        source.change { $0.running = true }
    }

    // MARK: - History

    @Test("History:代对不上或行号不在列表里 → FAILED_PRECONDITION(cursor_expired)")
    func historyCursorExpired() async throws {
        let source = FakeSource(RemoteConversation(rows: [Self.userRow(1, "问")], generation: Self.generation()))
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        try await withClient(port: port, token: token) { conversation in
            // 代对不上
            do {
                _ = try await conversation.history(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.generation = Self.generation("别的"); $0.beforeID = 1; $0.limit = 50 },
                        metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("代对不上应被拒")
            } catch let error as RPCError {
                #expect(error.code == .failedPrecondition)
                #expect(error.message.hasPrefix("cursor_expired: "))
            }
            // 行号不在列表里
            do {
                _ = try await conversation.history(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.generation = Self.generation(); $0.beforeID = 99; $0.limit = 50 },
                        metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("行号不在应被拒")
            } catch let error as RPCError {
                #expect(error.code == .failedPrecondition)
            }
            // 对上了:回它之前的行(这里没有了)
            let reply = try await conversation.history(
                request: GRPCCore.ClientRequest(
                    message: .with { $0.generation = Self.generation(); $0.beforeID = 1; $0.limit = 50 },
                    metadata: self.metadata(token)),
                options: self.options)
            #expect(reply.rows.isEmpty && !reply.more)
        }
    }

    @Test("History 翻出去的行记进在途流的账:之后这些行变了,流上以 updated 跟上")
    func historyRowsJoinTheLedger() async throws {
        let history = (1...60).map { Self.userRow(Int64($0), "旧 \($0)") }
        let source = FakeSource(RemoteConversation(
            rows: history + [Self.userRow(61, "最新")], blockStarts: [1], generation: Self.generation()))
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let box = EventBox(wanted: 2)

        async let received = try withClient(port: port, token: token) { conversation in
            try await self.collect(conversation, token: token, into: box)
        }
        #expect(await TestWaits.untilOnMain { box.count >= 1 })
        // 首条只有末尾至少 50 行(最旧的没带全);翻页把最旧的 10 行翻出来
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            let conversation = Vela_Remote_V1_ConversationService.Client(wrapping: client)
            let reply = try await conversation.history(
                request: GRPCCore.ClientRequest(
                    message: .with { $0.generation = Self.generation(); $0.beforeID = 11; $0.limit = 50 },
                    metadata: self.metadata(token)),
                options: self.options)
            #expect(reply.rows.map(\.id) == Array(1...10))
            #expect(!reply.more)
        }
        // 翻出来的行变了:流上以 updated 跟上(它已在账里)
        source.change { $0.rows[0].user.text = "旧 1(改)" }
        #expect(await TestWaits.untilOnMain { box.count >= 2 })
        let events = try await received
        guard case .updated(let row) = events[1].kind else { Issue.record("应是 updated"); return }
        #expect(row.id == 1 && row.user.text == "旧 1(改)")
    }

    // MARK: - Send

    @Test("Send:空话、空编号拒;同编号同文字不再执行;不同文字 bad_request;过了 10 分钟再来一遍")
    func sendValidationAndDedup() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let source = FakeSource(RemoteConversation(rows: [], generation: Self.generation()))
        let (server, port, _) = try await makeServer(source: source, clock: clock)
        defer { server.stop() }
        let token = "test-token"

        func send(_ text: String, id: String) async throws {
            _ = try await withGRPCClient(
                transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
            ) { client in
                let conversation = Vela_Remote_V1_ConversationService.Client(wrapping: client)
                _ = try await conversation.send(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.text = text; $0.clientRequestID = id },
                        metadata: self.metadata(token)),
                    options: self.options)
            }
        }

        // 空话与空编号
        for bad in [("   ", "id-1"), ("你好", "")] {
            do {
                try await send(bad.0, id: bad.1)
                Issue.record("空话或空编号应被拒")
            } catch let error as RPCError {
                #expect(error.code == .invalidArgument)
                #expect(error.message.hasPrefix("bad_request: "))
            }
        }
        #expect(source.sent.isEmpty)

        // 第一次:执行
        try await send("你好", id: "id-1")
        #expect(source.sent == ["你好"])
        // 同编号同文字重发(超时重试):不再执行,回成功
        try await send("你好", id: "id-1")
        #expect(source.sent == ["你好"])
        // 同编号不同文字:客户端有 bug,拒
        do {
            try await send("再来的话", id: "id-1")
            Issue.record("同编号不同文字应被拒")
        } catch let error as RPCError {
            #expect(error.code == .invalidArgument)
        }
        #expect(source.sent == ["你好"])
        // 过了去重窗口:同一个编号可以再来
        clock.advance(by: 601)
        try await send("你好", id: "id-1")
        #expect(source.sent == ["你好", "你好"])
    }

    // MARK: - Stop

    @Test("Stop 等于 Mac 上按 Esc:幂等,没在跑也回成功")
    func stopIsIdempotent() async throws {
        let source = FakeSource(RemoteConversation(rows: [], generation: Self.generation()))
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            let conversation = Vela_Remote_V1_ConversationService.Client(wrapping: client)
            for _ in 0..<2 {
                _ = try await conversation.stop(
                    request: GRPCCore.ClientRequest(
                        message: Vela_Remote_V1_StopRequest(), metadata: self.metadata(token)),
                    options: self.options)
            }
        }
        #expect(source.stopCount == 2)
    }

    @Test("服务的停机口:没有流打开时 shutdown 无害;有流打开时源被订阅,流清了不再订阅")
    func lifecycleSubscription() async throws {
        let source = FakeSource(RemoteConversation(rows: [], generation: Self.generation()))
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        // 没流打开:不订阅数据源
        #expect(source.onChange == nil)
        service.shutdown() // 幂等无害

        let box = EventBox(wanted: 1)
        _ = try await withClient(port: port, token: token) { conversation in
            try await self.collect(conversation, token: token, into: box)
        }
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams && source.onChange == nil })
    }
}
