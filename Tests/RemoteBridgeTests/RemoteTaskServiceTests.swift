import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridgeProto
import Testing
import TestWaits
@testable import RemoteBridge

/// 任务服务(真服务端 + 真客户端,只绑回环、端口内核分配):首条 snapshot 的组成、卡变推整份
/// (尾部 20 步)、两条流各收各的、停机 stream_cancelled 收尾、ListFinished 翻页与游标作废、
/// GetTask / StopTask / GetStepDetail 对错误表。
@Suite(.timeLimit(.minutes(2)))
@MainActor
struct RemoteTaskServiceTests {
    // MARK: - 造件

    /// 数据源的假件:一份可改的卡,变化时叫订阅方;停止与一步全文照适配器的分寸回
    /// (结果从卡上认:没有这个号、已结束的都不落到停止那一路)
    @MainActor
    final class FakeSource: RemoteTaskSource {
        var allCards: [Vela_Remote_V1_TaskCard]
        var onChange: (@MainActor () -> Void)?
        var stepAnswers: [String: RemoteTaskStepDetail] = [:]
        private(set) var stopped: [String] = []
        /// 干活 Agent 接上了没有(没接上时停止发不出去)
        private var stoppable = true

        init(_ cards: [Vela_Remote_V1_TaskCard]) {
            self.allCards = cards
        }

        func cards() -> [Vela_Remote_V1_TaskCard] { allCards }

        func setStoppable(_ value: Bool) { stoppable = value }

        /// 改卡并通知(变化经适配器合并到下一拍,假件同步叫)
        func change(_ transform: @MainActor (inout [Vela_Remote_V1_TaskCard]) -> Void) {
            transform(&allCards)
            onChange?()
        }

        func stop(taskID: String) -> RemoteTaskStopOutcome {
            guard let card = allCards.first(where: { $0.taskID == taskID }) else { return .noSuchTask }
            guard !RemoteTaskService.isFinished(card.column) else { return .finished }
            guard stoppable else { return .notReady }
            stopped.append(taskID)
            return .issued
        }

        func stepDetail(taskID: String, callID: String) async -> RemoteTaskStepDetail {
            guard allCards.contains(where: { $0.taskID == taskID }) else { return .noSuchTask }
            return stepAnswers["\(taskID)|\(callID)"] ?? .unavailable
        }
    }

    /// 一张卡(建卡先后按数组次序;steps 带调用号 call-1…)
    private nonisolated static func card(
        _ id: String, version: Int64, column: Vela_Remote_V1_TaskColumn,
        steps: Int = 0, kind: String = "desktop", instruction: String = "做一件事"
    ) -> Vela_Remote_V1_TaskCard {
        .with {
            $0.taskID = id
            $0.version = version
            $0.kind = kind
            $0.instruction = instruction
            $0.column = column
            $0.columnLabel = "进行中"
            $0.steps = steps > 0 ? (1...steps).map { i in
                .with { $0.seq = Int64(i); $0.tool = "look_up"; $0.note = "第 \(i) 步"; $0.callID = "call-\(i)" }
            } : []
            $0.stepCount = Int32(max(steps, 0))
        }
    }

    private func makeServer(source: FakeSource) async throws -> (RemoteServer, Int, RemoteTaskService) {
        let service = RemoteTaskService(source: source)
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
        private var events: [Vela_Remote_V1_TaskEvent] = []
        private let wanted: Int

        init(wanted: Int) { self.wanted = wanted }

        func append(_ event: Vela_Remote_V1_TaskEvent) {
            lock.withLock { events.append(event) }
        }

        var count: Int { lock.withLock { events.count } }

        func take() -> [Vela_Remote_V1_TaskEvent] {
            lock.withLock { events }
        }

        var satisfied: Bool { count >= wanted }
    }

    /// 打开任务流,把事件收进箱子,收够 `wanted` 笔就返回(客户端取消 RPC)
    private nonisolated func collect(
        _ tasks: Vela_Remote_V1_TaskService.Client<HTTP2ClientTransport.Posix>,
        token: String, into box: EventBox, finishedLimit: Int32 = 0
    ) async throws -> [Vela_Remote_V1_TaskEvent] {
        try await tasks.watch(
            request: GRPCCore.ClientRequest(
                message: .with { $0.finishedLimit = finishedLimit },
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
        _ tasks: Vela_Remote_V1_TaskService.Client<HTTP2ClientTransport.Posix>,
        token: String
    ) async throws -> (RPCError.Code, String)? {
        try await tasks.watch(
            request: GRPCCore.ClientRequest(
                message: Vela_Remote_V1_WatchTasksRequest(),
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
        _ body: @Sendable (Vela_Remote_V1_TaskService.Client<HTTP2ClientTransport.Posix>) async throws -> R
    ) async throws -> R {
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            try await body(Vela_Remote_V1_TaskService.Client(wrapping: client))
        }
    }

    // MARK: - 首条 snapshot

    @Test("首条 snapshot:没结束的全带、已结束的至多 finished_limit 张(按建卡先后)、more_finished 与 next_cursor")
    func firstSnapshotComposition() async throws {
        // 建卡先后交错:已派、已结束、进行中、已结束、已结束、已结束(4 张已结束,只带最近的 2 张)
        let source = FakeSource([
            Self.card("u-1", version: 1, column: .dispatched),
            Self.card("f-1", version: 4, column: .completed),
            Self.card("u-2", version: 2, column: .running),
            Self.card("f-2", version: 5, column: .failed),
            Self.card("f-3", version: 6, column: .stopped),
            Self.card("f-4", version: 7, column: .completed),
        ])
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let cursor = try await withClient(port: port, token: token) { tasks -> String in
            let events = try await self.collect(tasks, token: token, into: EventBox(wanted: 1), finishedLimit: 2)
            #expect(events.count == 1)
            guard case .snapshot(let snapshot) = events[0].kind else {
                Issue.record("首条应是 snapshot")
                return ""
            }
            #expect(snapshot.cards.map(\.taskID) == ["u-1", "u-2", "f-3", "f-4"]) // 按建卡先后,已结束只带最近的 2 张
            #expect(snapshot.moreFinished)
            return snapshot.nextCursor
        }
        #expect(!cursor.isEmpty)
        // snapshot 给的 next_cursor 接着往下翻:剩下两张已结束的,旧 → 新,翻完 more = false、不再给游标
        let reply = try await withClient(port: port, token: token) { tasks in
            try await tasks.listFinished(
                request: GRPCCore.ClientRequest(message: .with { $0.cursor = cursor }, metadata: self.metadata(token)),
                options: self.options)
        }
        #expect(reply.cards.map(\.taskID) == ["f-1", "f-2"])
        #expect(!reply.more && reply.nextCursor.isEmpty)
    }

    @Test("finished_limit 缺省 0 = 50;流上与翻页的卡都是尾部 20 步、step_count 是总数")
    func snapshotDefaultLimitAndStreamTail() async throws {
        // 55 张已结束:缺省带 50 张,更早还有 5 张
        let finished = (1...55).map { Self.card("f-\($0)", version: Int64($0), column: .completed, steps: 25) }
        let source = FakeSource(finished)
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        try await withClient(port: port, token: token) { tasks in
            let events = try await self.collect(tasks, token: token, into: EventBox(wanted: 1))
            guard case .snapshot(let snapshot) = events[0].kind else {
                Issue.record("首条应是 snapshot"); return
            }
            #expect(snapshot.cards.count == 50)
            #expect(snapshot.moreFinished && !snapshot.nextCursor.isEmpty)
            // 流上的卡:尾部 20 步,step_count 是总数
            let card = snapshot.cards[0]
            #expect(card.steps.count == 20)
            #expect(card.steps.map(\.seq) == Array(6...25))
            #expect(card.stepCount == 25)
        }
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams && source.onChange == nil })
    }

    @Test("流上的经手:「走了一步」只带最近 20 笔,换列、捎话、停止、没送到全带,仍按 seq 升序")
    func streamCardTrimsSteppedHandlings() {
        let others: [Int64: Vela_Remote_V1_TaskHandlingAction] = [
            1: .moved, 2: .moved, 5: .notice, 8: .stop, 9: .undelivered, 36: .moved,
        ]
        let full = Vela_Remote_V1_TaskCard.with {
            $0.handlings = (Int64(1)...36).map { seq in
                .with { $0.seq = seq; $0.action = others[seq] ?? .stepped }
            }
        }
        let trimmed = RemoteTaskService.streamCard(full).handlings
        let stepped = full.handlings.filter { $0.action == .stepped }.map(\.seq)
        #expect(stepped.count == 30)
        #expect(trimmed.filter { $0.action == .stepped }.map(\.seq) == Array(stepped.suffix(20)))
        #expect(trimmed.filter { $0.action != .stepped }.map(\.seq) == others.keys.sorted())
        #expect(trimmed.map(\.seq) == trimmed.map(\.seq).sorted())
    }

    // MARK: - Watch 的推送

    @Test("卡变了推那张卡的整份(updated):尾部 20 步、step_count、version;不以 OK 收尾")
    func watchPushesUpdatedCard() async throws {
        let source = FakeSource([Self.card("t-1", version: 1, column: .running, steps: 25)])
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let box = EventBox(wanted: 2)

        async let received = try withClient(port: port, token: token) { tasks in
            try await self.collect(tasks, token: token, into: box)
        }
        #expect(await TestWaits.untilOnMain { service.hasOpenStreams })
        // 卡变了(走了一步):version 变大才推
        source.change { all in
            all[0].version = 2
            all[0].stepCount = 26
            all[0].steps.append(.with { $0.seq = 26; $0.tool = "look_up"; $0.note = "第 26 步"; $0.callID = "call-26" })
        }
        #expect(await TestWaits.untilOnMain { box.count >= 2 })
        let events = try await received
        guard case .snapshot = events[0].kind else { Issue.record("首条应是 snapshot"); return }
        guard case .updated(let card) = events[1].kind else { Issue.record("第二笔应是 updated"); return }
        #expect(card.taskID == "t-1" && card.version == 2)
        #expect(card.steps.count == 20 && card.stepCount == 26)
        #expect(card.steps.last?.seq == 26)
        // 同一 version 再变一次别的内容(重复通知):不推
        source.change { _ in }
        try await Task.sleep(for: .milliseconds(100))
        #expect(box.count == 2)
    }

    @Test("多台手机各开各的流:同一次变化两条流都收到;一条断开不影响另一条")
    func twoStreamsEachGetUpdates() async throws {
        let source = FakeSource([Self.card("t-1", version: 1, column: .running)])
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let boxA = EventBox(wanted: 2)
        let boxB = EventBox(wanted: 2)

        async let receivedA = try withClient(port: port, token: token) { tasks in
            try await self.collect(tasks, token: token, into: boxA)
        }
        async let receivedB = try withClient(port: port, token: token) { tasks in
            try await self.collect(tasks, token: token, into: boxB)
        }
        #expect(await TestWaits.untilOnMain { boxA.count >= 1 && boxB.count >= 1 })
        source.change { all in all[0].version = 2 }
        #expect(await TestWaits.untilOnMain { boxA.count >= 2 && boxB.count >= 2 })
        for events in [try await receivedA, try await receivedB] {
            guard case .updated(let card) = events[1].kind else {
                Issue.record("第二笔应是 updated"); continue
            }
            #expect(card.version == 2)
        }
    }

    // MARK: - 停机

    @Test("服务的停机口:shutdown() 让在途的流以 UNAVAILABLE + stream_cancelled 收尾(ErrorInfo.reason),不以 OK 收尾")
    func shutdownEndsOpenStreams() async throws {
        let source = FakeSource([])
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        async let outcome = try withClient(port: port, token: token) { tasks in
            try await self.readUntilError(tasks, token: token)
        }
        #expect(await TestWaits.untilOnMain { service.hasOpenStreams })
        service.shutdown()
        service.shutdown() // 幂等
        let ended = try await outcome
        let (code, reason) = try #require(ended, "停机后流应以错误收尾,不以 OK")
        #expect(code == .unavailable)
        #expect(reason == "stream_cancelled")
        #expect(await TestWaits.untilOnMain { !service.hasOpenStreams })
    }

    // MARK: - ListFinished

    @Test("ListFinished:第一页(缺省从最近的已结束卡起)、顺着 next_cursor 翻到尽头、limit 的缺省")
    func listFinishedPaging() async throws {
        let finished = (1...5).map { Self.card("f-\($0)", version: Int64($0), column: .completed) }
        let source = FakeSource(finished)
        let (server, port, service) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"
        let exhaustedCursor = service.cursor("f-1") // 边界 = 最早一张:已翻到尽头

        try await withClient(port: port, token: token) { tasks in
            // 第一页(缺省 limit):最近的 2 张,旧 → 新
            let first = try await tasks.listFinished(
                request: GRPCCore.ClientRequest(message: .with { $0.limit = 2 }, metadata: self.metadata(token)),
                options: self.options)
            #expect(first.cards.map(\.taskID) == ["f-4", "f-5"] && first.more && !first.nextCursor.isEmpty)
            // 第二页:再往前 2 张
            let second = try await tasks.listFinished(
                request: GRPCCore.ClientRequest(
                    message: .with { $0.cursor = first.nextCursor; $0.limit = 2 },
                    metadata: self.metadata(token)),
                options: self.options)
            #expect(second.cards.map(\.taskID) == ["f-2", "f-3"] && second.more && !second.nextCursor.isEmpty)
            // 第三页:只剩最早一张,more = false、不再给游标
            let third = try await tasks.listFinished(
                request: GRPCCore.ClientRequest(
                    message: .with { $0.cursor = second.nextCursor; $0.limit = 2 },
                    metadata: self.metadata(token)),
                options: self.options)
            #expect(third.cards.map(\.taskID) == ["f-1"] && !third.more && third.nextCursor.isEmpty)
            // 翻完再翻(边界是最早一张):空页
            let fourth = try await tasks.listFinished(
                request: GRPCCore.ClientRequest(
                    message: .with { $0.cursor = exhaustedCursor; $0.limit = 2 },
                    metadata: self.metadata(token)),
                options: self.options)
            #expect(fourth.cards.isEmpty && !fourth.more)
            // 缺省 limit = 50:5 张全带
            let all = try await tasks.listFinished(
                request: GRPCCore.ClientRequest(message: Vela_Remote_V1_ListFinishedTasksRequest(),
                                                metadata: self.metadata(token)),
                options: self.options)
            #expect(all.cards.map(\.taskID) == ["f-1", "f-2", "f-3", "f-4", "f-5"] && !all.more)
        }
    }

    @Test("ListFinished:认不得的游标与重启后的游标(另一次启动的标识)都 FAILED_PRECONDITION(cursor_expired)")
    func listFinishedCursorExpired() async throws {
        let finished = (1...3).map { Self.card("f-\($0)", version: Int64($0), column: .completed) }
        let (server, port, service) = try await makeServer(source: FakeSource(finished))
        defer { server.stop() }
        let token = "test-token"

        // 重启的模拟:另一个服务实例带另一个启动标识,照真编法造一个游标;回到本服务用 → 标识对不上
        let staleCursor = RemoteTaskService(source: FakeSource(finished)).cursor("f-2")
        let exhaustedCursor = service.cursor("f-1") // 边界在本服务里认得出(同一次启动)

        try await withClient(port: port, token: token) { tasks in
            // 空页、more = false(翻到了尽头再翻)
            let exhausted = try await tasks.listFinished(
                request: GRPCCore.ClientRequest(message: .with { $0.cursor = exhaustedCursor },
                                                metadata: self.metadata(token)),
                options: self.options)
            #expect(exhausted.cards.isEmpty && !exhausted.more)
            // 认不得的三种:随便一段、写法对但标识是别的启动的、格式对不对都一样拒
            for bad in ["随便一段", "finished|别的标识|f-1", staleCursor] {
                do {
                    _ = try await tasks.listFinished(
                        request: GRPCCore.ClientRequest(message: .with { $0.cursor = bad }, metadata: self.metadata(token)),
                        options: self.options)
                    Issue.record("认不得的游标应被拒:\(bad)")
                } catch let error as RPCError {
                    #expect(error.code == .failedPrecondition)
                    var reason = String(error.message.prefix(while: { $0 != ":" }))
                    if let status = try? error.unpackGoogleRPCStatus(),
                       let info = status.details.compactMap(\.errorInfo).first {
                        reason = info.reason
                    }
                    #expect(reason == "cursor_expired")
                }
            }
        }
    }

    // MARK: - GetTask

    @Test("GetTask:整份带全部步进;没有这个任务号 NOT_FOUND(no_such_task);任务号格式不对 INVALID_ARGUMENT(bad_request)")
    func getTaskResults() async throws {
        let source = FakeSource([Self.card("t-1", version: 3, column: .running, steps: 25)])
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        try await withClient(port: port, token: token) { tasks in
            let reply = try await tasks.getTask(
                request: GRPCCore.ClientRequest(message: .with { $0.taskID = "t-1" }, metadata: self.metadata(token)),
                options: self.options)
            #expect(reply.card.taskID == "t-1")
            #expect(reply.card.steps.count == 25) // 整份:全部步进,不截尾部
            #expect(reply.card.version == 3)

            for (taskID, code, reason) in [("t-x", RPCError.Code.notFound, "no_such_task"),
                                           ("bad id!", RPCError.Code.invalidArgument, "bad_request")] {
                do {
                    _ = try await tasks.getTask(
                        request: GRPCCore.ClientRequest(message: .with { $0.taskID = taskID }, metadata: self.metadata(token)),
                        options: self.options)
                    Issue.record("\(taskID) 应被拒")
                } catch let error as RPCError {
                    #expect(error.code == code)
                    var got = String(error.message.prefix(while: { $0 != ":" }))
                    if let status = try? error.unpackGoogleRPCStatus(),
                       let info = status.details.compactMap(\.errorInfo).first {
                        got = info.reason
                    }
                    #expect(got == reason)
                }
            }
        }
    }

    // MARK: - StopTask

    @Test("StopTask:已发出回空;没有这个任务号 NOT_FOUND;已结束 FAILED_PRECONDITION(task_finished);格式不对 bad_request")
    func stopTaskResults() async throws {
        let source = FakeSource([
            Self.card("t-run", version: 2, column: .running),
            Self.card("t-done", version: 5, column: .completed),
        ])
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        try await withClient(port: port, token: token) { tasks in
            // 已发出
            _ = try await tasks.stopTask(
                request: GRPCCore.ClientRequest(message: .with { $0.taskID = "t-run" }, metadata: self.metadata(token)),
                options: self.options)
            #expect(await TestWaits.untilOnMain { source.stopped == ["t-run"] })
            // 干活 Agent 还没接上:没发出去,INTERNAL(internal)
            await source.setStoppable(false)
            do {
                _ = try await tasks.stopTask(
                    request: GRPCCore.ClientRequest(message: .with { $0.taskID = "t-run" }, metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("没接上时应被拒")
            } catch let error as RPCError {
                #expect(error.code == .internalError)
                #expect(error.message.hasPrefix("internal: "))
            }
            #expect(await TestWaits.untilOnMain { source.stopped == ["t-run"] }) // 没有多发一次
            // 已结束:发出之前就拒,不落到停止那一路
            do {
                _ = try await tasks.stopTask(
                    request: GRPCCore.ClientRequest(message: .with { $0.taskID = "t-done" }, metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("已结束的任务应被拒")
            } catch let error as RPCError {
                #expect(error.code == .failedPrecondition)
                #expect(error.message.hasPrefix("task_finished: "))
            }
            // 没有这个任务号
            do {
                _ = try await tasks.stopTask(
                    request: GRPCCore.ClientRequest(message: .with { $0.taskID = "t-x" }, metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("没有的任务应被拒")
            } catch let error as RPCError {
                #expect(error.code == .notFound)
            }
            // 格式不对:先判,不落到停止那一路
            do {
                _ = try await tasks.stopTask(
                    request: GRPCCore.ClientRequest(message: .with { $0.taskID = "bad/id" }, metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("格式不对的任务号应被拒")
            } catch let error as RPCError {
                #expect(error.code == .invalidArgument)
            }
            #expect(await TestWaits.untilOnMain { source.stopped == ["t-run"] }) // 已发出之外的两处都拒在闸外
        }
    }

    // MARK: - GetStepDetail

    @Test("GetStepDetail:取到回全文与用量;call_id 空、任务号格式不对 bad_request;没有任务号 NOT_FOUND;取不到 step_unavailable")
    func getStepDetailResults() async throws {
        let source = FakeSource([Self.card("t-1", version: 1, column: .running, steps: 2)])
        source.stepAnswers = ["t-1|call-2": .found(
            text: "工具结果全文",
            usage: .with { $0.input = 120; $0.output = 30; $0.total = 150 })]
        let (server, port, _) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        try await withClient(port: port, token: token) { tasks in
            // 取到:全文 + 用量
            let found = try await tasks.getStepDetail(
                request: GRPCCore.ClientRequest(
                    message: .with { $0.taskID = "t-1"; $0.callID = "call-2" },
                    metadata: self.metadata(token)),
                options: self.options)
            #expect(found.text == "工具结果全文")
            #expect(found.usage.input == 120 && found.usage.total == 150)

            // call_id 为空
            do {
                _ = try await tasks.getStepDetail(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.taskID = "t-1"; $0.callID = "" },
                        metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("call_id 为空应被拒")
            } catch let error as RPCError {
                #expect(error.code == .invalidArgument)
            }
            // 没有这个任务号
            do {
                _ = try await tasks.getStepDetail(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.taskID = "t-x"; $0.callID = "call-2" },
                        metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("没有的任务应被拒")
            } catch let error as RPCError {
                #expect(error.code == .notFound)
                #expect(error.message.hasPrefix("no_such_task: "))
            }
            // 这一步不在(假件没备这个调用号)
            do {
                _ = try await tasks.getStepDetail(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.taskID = "t-1"; $0.callID = "call-99" },
                        metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("取不到的步骤应被拒")
            } catch let error as RPCError {
                #expect(error.code == .failedPrecondition)
                #expect(error.message.hasPrefix("step_unavailable: "))
            }
            // 任务号格式不对
            do {
                _ = try await tasks.getStepDetail(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.taskID = "t 1"; $0.callID = "call-2" },
                        metadata: self.metadata(token)),
                    options: self.options)
                Issue.record("格式不对的任务号应被拒")
            } catch let error as RPCError {
                #expect(error.code == .invalidArgument)
            }
        }
    }

    // MARK: - 纯函数

    @Test("纯函数:limit 的缺省与上限、整份与流上卡的截法、snapshotPage 与 finishedPage 的边界")
    func pureHelpers() throws {
        #expect(RemoteTaskService.clampLimit(0) == 50)
        #expect(RemoteTaskService.clampLimit(-3) == 50)
        #expect(RemoteTaskService.clampLimit(10) == 10)
        #expect(RemoteTaskService.clampLimit(600) == 500)

        // 流上的卡一律截尾部(整份走 GetTask,不经这一手,那边已验过 25 步全带)
        let full = Self.card("t-1", version: 1, column: .running, steps: 25)
        #expect(RemoteTaskService.streamCard(full).steps.count == 20)
        #expect(RemoteTaskService.streamCard(full).stepCount == 25)
        let short = Self.card("t-2", version: 1, column: .running, steps: 5)
        #expect(RemoteTaskService.streamCard(short).steps.count == 5)

        // 没有已结束的卡:全带、more = false、没有游标
        let unfinished = [Self.card("u-1", version: 1, column: .dispatched)]
        let page = RemoteTaskService.snapshotPage(unfinished, finishedLimit: 50)
        #expect(page.cards.map(\.taskID) == ["u-1"] && !page.moreFinished && page.oldestKeptFinishedID == nil)

        // 已结束的卡不超过 limit:全带
        let few = unfinished + [Self.card("f-1", version: 2, column: .completed)]
        let whole = RemoteTaskService.snapshotPage(few, finishedLimit: 50)
        #expect(whole.cards.count == 2 && !whole.moreFinished)

        // 空列表的第一页与边界不在已结束的卡里
        #expect(RemoteTaskService.finishedPage([], afterBoundary: nil, limit: 50)?.cards.isEmpty == true)
        #expect(RemoteTaskService.finishedPage(few, afterBoundary: "nope", limit: 50) == nil)
        // 游标指着的那件接着做、又没结束了:照样从它的位置往前翻
        let resumed = [Self.card("f-1", version: 1, column: .completed), Self.card("f-2", version: 2, column: .running),
                       Self.card("f-3", version: 1, column: .completed)]
        #expect(RemoteTaskService.finishedPage(resumed, afterBoundary: "f-2", limit: 50)?.cards.map(\.taskID) == ["f-1"])
    }

    @Test("任务号认下划线(直通给 data_sync 这类);带 / 与 .. 的照样拒绝")
    func taskIDFormat() {
        for good in ["t-1", "ev-7-data_sync"] {
            #expect(throws: Never.self) { try RemoteTaskService.checkTaskID(good) }
        }
        for bad in ["", "a/b", "..", "a..b", "a b", "任务", String(repeating: "a", count: 65)] {
            #expect(throws: (any Error).self, "\(bad)") { try RemoteTaskService.checkTaskID(bad) }
        }
    }
}
