import AgentCore
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import RemoteBridge
import RemoteBridgeProto
import SwiftProtobuf
import TestWaits
import Testing
@testable import Session
@testable import Vela

/// 跨端对账的夹具(ADR-0036 第 4 步):Mac 端用真的消息列表、真的适配器、真的服务端与真的客户端(只绑回环),
/// 在一个固定的场景里把开对话流会下发的全部内容(首条整份、增量、翻页、换了一场对话的收尾、重开)存成
/// `proto/vela/remote/v1/testdata/conversation.json`;Android 端的测试读同一份,逐条喂给它的归约、与每一步的
/// `after` 比对。两端的客户端规矩各按契约(conversation.proto)实现一遍,在夹具上碰面。
/// 平时这条测试重跑场景,与文件逐步逐条对,对不上就红(Mac 端的行为有意变了才重录);
/// 带 `VELA_WRITE_CONVERSATION_FIXTURE=1` 时重写文件。本次启动的编号、会话编号是随机的,写盘前换成固定占位。
/// 发话与停止是一元调用、不带内容,不在这里:手机那头的重发与编号各测各的
@MainActor
@Suite("ConversationFlowFixture", .timeLimit(.minutes(1)))
struct ConversationFlowFixtureTests {
    private typealias Client = Vela_Remote_V1_ConversationService.Client<HTTP2ClientTransport.Posix>
    private typealias Rig = PhoneConversationSourceTests.Rig

    /// Tests/VelaTests/本文件 → 仓库根
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let fixturePath = "proto/vela/remote/v1/testdata/conversation.json"
    /// 首条整份的 limit:取小值,让快照页之外还有行,翻页走得到
    nonisolated private static let limit: Int32 = 3
    nonisolated private static let token = "test-token"

    /// gRPC 状态码的名字(按数值;与语言无关)
    nonisolated private static let codeNames: [Int: String] = [
        1: "CANCELLED", 2: "UNKNOWN", 3: "INVALID_ARGUMENT", 4: "DEADLINE_EXCEEDED", 5: "NOT_FOUND",
        6: "ALREADY_EXISTS", 7: "PERMISSION_DENIED", 8: "RESOURCE_EXHAUSTED", 9: "FAILED_PRECONDITION",
        10: "ABORTED", 11: "OUT_OF_RANGE", 12: "UNIMPLEMENTED", 13: "INTERNAL", 14: "UNAVAILABLE",
        15: "DATA_LOSS", 16: "UNAUTHENTICATED",
    ]

    // MARK: - 场景

    @Test("对话流的夹具:重跑场景,与 proto/vela/remote/v1/testdata/conversation.json 逐步一致")
    func recordedFlowMatchesTheFixture() async throws {
        let steps = try await recordScenario()
        let fresh = try Self.tree(from: steps)
        let url = Self.repoRoot.appendingPathComponent(Self.fixturePath)
        if ProcessInfo.processInfo.environment["VELA_WRITE_CONVERSATION_FIXTURE"] != nil {
            let data = try JSONSerialization.data(withJSONObject: fresh, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (data + Data("\n".utf8)).write(to: url)
            return
        }

        guard let recorded = try? Data(contentsOf: url) else {
            Issue.record("夹具文件还没有(\(Self.fixturePath)):带 VELA_WRITE_CONVERSATION_FIXTURE=1 重跑本测试生成")
            return
        }
        let recordedTree = try #require(
            try JSONSerialization.jsonObject(with: recorded) as? [String: Any], "夹具文件的顶层应是一个对象")
        #expect((fresh["scenario"] as? String) == (recordedTree["scenario"] as? String))
        #expect((fresh["limit"] as? Int) == (recordedTree["limit"] as? Int))
        let freshSteps = try Self.stepTrees(fresh["steps"])
        let recordedSteps = try Self.stepTrees(recordedTree["steps"])
        #expect(freshSteps.count == recordedSteps.count, "步数变了:\(recordedSteps.count) → \(freshSteps.count)")
        for (index, pair) in zip(freshSteps, recordedSteps).enumerated() {
            let freshData = try JSONSerialization.data(withJSONObject: pair.0, options: .sortedKeys)
            let recordedData = try JSONSerialization.data(withJSONObject: pair.1, options: .sortedKeys)
            if freshData != recordedData {
                Issue.record("""
                    第 \(index + 1) 步与夹具不一致(\(steps[index].note)):Mac 端的行为有意变了,\
                    就带 VELA_WRITE_CONVERSATION_FIXTURE=1 重跑本测试重录
                    """)
            }
        }
    }

    /// 跑一遍场景,记下每一步手机收到的内容
    private func recordScenario() async throws -> [Step] {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let rig = try Rig(clock: clock)
        try await Self.writeHistory(into: rig)
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0, services: [RemoteConversationService(source: rig.source)],
            auth: AuthServerInterceptor.Config(token: Self.token, admission: RemoteNetwork.loopback.admission))
        defer { server.stop() }
        let run = Run(rig: rig, clock: clock)
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: server.port), transportSecurity: .plaintext)
        ) { client in
            try await run.play(Client(wrapping: client))
        }
        return run.steps
    }

    private static func search(_ id: String, _ query: String) -> AgentCore.ToolCall {
        AgentCore.ToolCall(id: id, name: MainAgentTools.searchToolName, args: ["query": query])
    }

    /// 开流之前的三轮历史(照日志的写法摆):第二轮两次工具调用,合成一个工具组
    private static func writeHistory(into rig: Rig) async throws {
        try rig.record(id: "h1", text: Rig.phoneSaid("h1", "帮我看一眼今天的日程"))
        try rig.reply("下午三点有一个评审,其余没有安排。", turn: 1)
        try rig.record(id: "h2", text: Rig.phoneSaid("h2", "查一下最近的提交"))
        try rig.reply("", calls: [search("c1", "最近的提交")], turn: 2)
        try rig.result(callID: "c1", "最近三笔都是手机遥控的改动", turn: 2)
        try rig.reply("", calls: [search("c2", "没推送的提交")], step: 2, turn: 2)
        try rig.result(callID: "c2", "都推送了", step: 2, turn: 2)
        try rig.reply("最近三笔都是手机遥控的改动,都已推送。", step: 3, turn: 2)
        try rig.record(id: "h3", text: Rig.phoneSaid("h3", "谢谢"))
        try rig.reply("不客气。", turn: 3)
        #expect(await TestWaits.untilOnMain { rig.feed.messages.count == 8 })
    }

    // MARK: - 一步的记录、手机上的列表

    /// 一步的记录
    private struct Step {
        var note: String
        /// 这一步开了一条新流(值是首条整份的 limit)
        var open: Int32? = nil
        var events: [Vela_Remote_V1_ConversationEvent] = []
        /// 这一步翻的一页(请求与回复)
        var history: (request: Vela_Remote_V1_HistoryRequest, reply: Vela_Remote_V1_HistoryReply)? = nil
        /// 这一步流收尾了(状态码与 ErrorInfo 的 reason)
        var streamEnded: StreamEnd? = nil
        /// 这一步之后手机应有的列表
        var after: Phone
    }

    /// 流收尾的状态
    private struct StreamEnd: Equatable, Sendable {
        var code: String
        var reason: String
    }

    /// 手机上的列表:按契约注释里的客户端规矩收事件(与 Android 端的归约各写各的,在夹具上碰面)
    private struct Phone: Equatable {
        var generation = Vela_Remote_V1_Generation()
        var rows: [Vela_Remote_V1_Row] = []
        var more = false
        var draft: Vela_Remote_V1_Draft?
        var running = false
        var permissionMode: Vela_Remote_V1_PermissionMode = .unspecified
        var effort: Vela_Remote_V1_Effort = .unspecified

        mutating func apply(_ event: Vela_Remote_V1_ConversationEvent) {
            switch event.kind {
            case .snapshot(let snapshot):
                // 整份替换:代换了丢掉旧行
                generation = snapshot.generation
                rows = Array(snapshot.rows)
                more = snapshot.more
                draft = snapshot.hasDraft ? snapshot.draft : nil
                running = snapshot.running
                permissionMode = snapshot.permissionMode
                effort = snapshot.effort
            case .added(let added):
                let at: Int
                if added.hasAfterID {
                    // after_id 给了而手里没有那一行 → 忽略
                    guard let index = rows.firstIndex(where: { $0.id == added.afterID }) else { return }
                    at = index + 1
                } else {
                    // 插在最前而前面还有没翻到的 → 忽略,翻页时会带上它
                    if more { return }
                    at = 0
                }
                rows.insert(added.row, at: at)
            case .updated(let row):
                // 手里有这一行就整行替换,没有就忽略
                guard let index = rows.firstIndex(where: { $0.id == row.id }) else { return }
                rows[index] = row
            case .removed(let id):
                rows.removeAll { $0.id == id }
            case .draftDelta(let delta):
                // 编号对得上手里草稿才追加
                guard let current = draft, current.id == delta.id else { return }
                draft = .with { $0.id = current.id; $0.text = current.text + delta.text }
            case .draftReset(let reset):
                // 缺省 = 撤了
                draft = reset.hasDraft ? reset.draft : nil
            case .running(let value):
                running = value
            case .permissionMode(let mode):
                permissionMode = mode
            case .effort(let value):
                effort = value
            case .none:
                break
            }
        }

        /// 翻页的一页:更早的行插到最前,more 换成回复里的
        mutating func applyHistory(_ reply: Vela_Remote_V1_HistoryReply) {
            rows.insert(contentsOf: reply.rows, at: 0)
            more = reply.more
        }
    }

    /// 场景的进行:每一步做一件事、等列表落定、等服务端把这一步的事件发到,记下
    @MainActor
    private final class Run {
        let rig: Rig
        let clock: TestClock
        /// 客户端收到的事件(转发闭包往里放)
        let box = EventBox()
        private(set) var steps: [Step] = []
        /// 服务端的账的镜像:开流时是快照页,之后每一步对齐整份(广播之后服务端也这样对齐)。
        /// 只用来算这一步该发几笔——当等待的终点,并与手机实收的比
        private var ledger: RemoteConversationLedger?
        /// 手机此刻应有的列表
        private var phone = Phone()
        /// 在途的流:读到收尾为止
        private var stream: Task<StreamEnd?, Error>?

        init(rig: Rig, clock: TestClock) {
            self.rig = rig
            self.clock = clock
        }

        func play(_ conversation: Client) async throws {
            try await open(conversation, note: "开流:首条是整份,只带末尾一页,前面还有")
            let said = Rig.phoneSaid("p1", "帮我把这一段整理成三点")
            try await step("手机发了一句:进收件口,先以「待处理」的行上屏", until: {
                self.rig.feed.messages.contains { $0.kind == .user("帮我把这一段整理成三点", .phone) && $0.mark == .pending }
            }) {
                try self.rig.splice(id: "p1", text: said)
            }
            try await step("主 Agent 读走那句话:入账成日志行,行上的「待处理」标记去掉", until: {
                self.rig.feed.messages.contains { $0.kind == .user("帮我把这一段整理成三点", .phone) && $0.mark == nil }
            }) {
                try self.rig.inbox.claim(.nextTurn, turn: 4)
                try self.rig.record(id: "p1", text: said)
            }
            try await step("主 Agent 开跑:这一轮的组头转成正在跑、带起跑时刻", until: { self.rig.feed.isRunning }) {
                self.rig.feed.turnBegan()
            }
            try await step("草稿开写:整段重设", until: { self.rig.source.snapshot().draft?.text == "好的," }) {
                self.rig.feed.handle(TextDelta("好的,"))
            }
            try await step("草稿接字", until: { self.rig.source.snapshot().draft?.text == "好的,我先看一遍。" }) {
                self.rig.feed.handle(TextDelta("我先看一遍。"))
            }
            try await step("第一步入账:带工具调用的消息——草稿撤掉、文字成过程行、工具调用行在跑",
                           until: { self.tool("c3") != nil }) {
                try self.rig.reply("好的,我先看一遍。", calls: [ConversationFlowFixtureTests.search("c3", "这一段的要点")], turn: 4)
            }
            try await step("工具结果到:那一行改成已完成", until: { self.tool("c3")?.tool.result == "找到三段" }) {
                try self.rig.result(callID: "c3", "找到三段", turn: 4)
            }
            try await step("第二步:又一次工具调用——两次调用连成一段、合成工具组", until: { self.tool("c4") != nil }) {
                try self.rig.reply("", calls: [ConversationFlowFixtureTests.search("c4", "每一段的中心句")], step: 2, turn: 4)
            }
            try await step("第二次的结果到", until: { self.tool("c4")?.tool.result == "都找到了" }) {
                try self.rig.result(callID: "c4", "都找到了", step: 2, turn: 4)
            }
            try await step("最终回复入账", until: {
                self.rig.feed.messages.contains { $0.kind == .assistant("整理成三点:要点、中心句、下一步。") }
            }) {
                try self.rig.reply("整理成三点:要点、中心句、下一步。", step: 3, turn: 4)
            }
            try await step("这一轮出错收尾:出一行提示、组头写已工作 1 秒、不再在跑", until: {
                !self.rig.feed.isRunning && self.rig.feed.messages.contains { if case .notice = $0.kind { return true }
                    return false }
            }) {
                self.clock.advance(by: 1)
                self.rig.feed.endTurn(.failed, reason: "模型超时")
            }
            try await history(
                conversation, note: "往前翻页:更早的行接在最前,翻到头了",
                beforeID: try #require(self.phone.rows.first).id, limit: ConversationFlowFixtureTests.limit)
            try await step("Mac 上换了权限档", until: { self.rig.source.snapshot().permissionMode == .autoApprove }) {
                self.rig.permissions.setMode(.autoApprove)
            }
            try await step("启动期攒着的话上屏:标「待发送」", until: { self.rig.feed.messages.contains { $0.mark == .unsent } }) {
                self.rig.feed.addUnsentInput(id: "u1", text: "先攒着的一句", source: .phone)
            }
            try await step("攒着的话发出去了:那一行删掉", until: { self.rig.feed.messages.allSatisfy { $0.mark != .unsent } }) {
                self.rig.feed.removeUnsentInput(id: "u1")
            }
            // 照切回旧对话的做法:先清列表、跟上另一场、出一行提示(MainAgentRunner+Resume)
            try await ended("换了一场对话:这条流以 UNAVAILABLE(conversation_switched)收尾") {
                self.rig.feed.reset()
                try self.rig.followAnother()
                self.rig.feed.addNotice("已切回 今天 11:42 的对话")
            }
            try await open(conversation, note: "重开:新的一场,整份换掉")
            stream?.cancel()
        }

        /// 列表上的工具调用行
        private var toolRows: [Vela_Remote_V1_Row] {
            rig.source.snapshot().rows.filter { if case .tool = $0.kind { return true }
                return false }
        }

        /// 编号为 `callID` 的工具调用行
        private func tool(_ callID: String) -> Vela_Remote_V1_Row? {
            toolRows.first { $0.tool.callID == callID }
        }

        /// 开一条流:首条是整份,手机整份换掉
        private func open(_ conversation: Client, note: String) async throws {
            let before = box.count
            let box = self.box
            stream = Task {
                try await ConversationFlowFixtureTests.readStream(conversation, token: ConversationFlowFixtureTests.token, limit: ConversationFlowFixtureTests.limit, into: box)
            }
            #expect(await TestWaits.untilOnMain { self.box.count >= before + 1 }, "等不到首条整份")
            let first = try #require(box.events.dropFirst(before).first)
            guard case .snapshot(let snapshot) = first.kind else {
                Issue.record("首条应是整份,实际:\(first.kind)"); return
            }
            ledger = RemoteConversationLedger(
                rows: Array(snapshot.rows), draft: snapshot.hasDraft ? snapshot.draft : nil,
                running: snapshot.running, permissionMode: snapshot.permissionMode, effort: snapshot.effort,
                generation: snapshot.generation)
            phone.apply(first)
            steps.append(Step(note: note, open: ConversationFlowFixtureTests.limit, events: [first], after: phone))
        }

        /// 一步:做事、等列表落定;等服务端把这一步的事件发到手机,记下。这一步的变化可能分几拍到:
        /// 每一拍按增量算法算该发几笔、等到、对一遍,直到服务端没有可发的(该发几笔的账从开流那一份起,
        /// 每拍之后对齐整份——服务端也这样对齐)
        private func step(_ note: String, until settled: @MainActor () -> Bool, _ body: () throws -> Void) async throws {
            // 先记下箱子里的笔数再做事:事件可能在等「落定」的工夫就到了
            let before = box.count
            try body()
            #expect(await TestWaits.untilOnMain { settled() }, """
                等不到这一步在列表上的结果:\(note);列表此刻 \(rig.feed.messages.map { "\($0.id):\($0.kind)" }),\
                草稿 \(String(describing: rig.feed.draftID)),在跑 \(rig.feed.isRunning)
                """)
            guard var mirror = ledger else {
                Issue.record("流没开:\(note)"); return
            }
            var received: [Vela_Remote_V1_ConversationEvent] = []
            var current = rig.source.snapshot()
            for _ in 0..<10 {
                current = rig.source.snapshot()
                let expected: [Vela_Remote_V1_ConversationEvent]
                switch RemoteConversationDelta.delta(from: mirror, to: current) {
                case .events(let events): expected = events
                case .replace(let snapshot): expected = [.with { $0.snapshot = snapshot }]
                case .switched:
                    Issue.record("这一步不该换了一场对话:\(note)"); return
                }
                if expected.isEmpty { break }
                let wanted = before + received.count + expected.count
                #expect(await TestWaits.untilOnMain { self.box.count >= wanted }, "等不到这一步的事件到手机:\(note)")
                let batch = Array(box.events.dropFirst(before + received.count).prefix(expected.count))
                #expect(batch == expected, "手机实收的与服务端该发的不一致:\(note)")
                received += batch
                mirror = RemoteConversationLedger(
                    rows: current.rows, draft: current.draft, running: current.running,
                    permissionMode: current.permissionMode, effort: current.effort, generation: current.generation)
            }
            // 循环走满了(一步里变了十拍以上)还没收敛:如实报出来,不静默少记
            switch RemoteConversationDelta.delta(from: mirror, to: rig.source.snapshot()) {
            case .events(let left) where left.isEmpty: break
            case let left: Issue.record("这一步变了十拍还没变完,还有没记下的:\(note) — \(left)")
            }
            #expect(!received.isEmpty, "这一步什么都没变:\(note)")
            self.ledger = mirror
            for event in received { phone.apply(event) }
            steps.append(Step(note: note, events: received, after: phone))
            // 手机手里的每一行与服务端同一行号的内容一致(行只在服务端产生,客户端不改内容)
            let serverByID = Dictionary(current.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            #expect(phone.rows.allSatisfy { serverByID[$0.id] == $0 }, "手机手里的行与服务端对不上:\(note)")
        }

        /// 翻一页:一元调用;手机把这一页插到最前
        private func history(_ conversation: Client, note: String, beforeID: Int64, limit: Int32) async throws {
            guard let ledger else {
                Issue.record("流没开:\(note)"); return
            }
            let request = Vela_Remote_V1_HistoryRequest.with {
                $0.generation = ledger.generation
                $0.beforeID = beforeID
                $0.limit = limit
            }
            let reply = try await conversation.history(
                request: GRPCCore.ClientRequest(message: request, metadata: ConversationFlowFixtureTests.metadata(ConversationFlowFixtureTests.token)),
                options: ConversationFlowFixtureTests.options)
            phone.applyHistory(reply)
            steps.append(Step(note: note, history: (request, reply), after: phone))
        }

        /// 流收尾的一步:做完事等这条流结束,记下收尾的状态;手机手里的列表不动
        private func ended(_ note: String, _ body: () throws -> Void) async throws {
            try body()
            guard let stream else {
                Issue.record("流没开:\(note)"); return
            }
            guard let end = try await stream.value else {
                Issue.record("流以 OK 收尾(不该发生):\(note)"); return
            }
            self.stream = nil
            steps.append(Step(note: note, streamEnded: end, after: phone))
        }
    }

    // MARK: - 客户端

    nonisolated private static func metadata(_ token: String) -> Metadata {
        var metadata = Metadata()
        metadata.addString(token, forKey: "authorization")
        return metadata
    }

    nonisolated private static var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        return options
    }

    /// 一条流读到收尾为止:收到的事件放进箱子,返回收尾的状态;以 OK 收尾返回 nil(不该发生)
    nonisolated private static func readStream(
        _ conversation: Client, token: String, limit: Int32, into box: EventBox
    ) async throws -> StreamEnd? {
        try await conversation.open(
            request: GRPCCore.ClientRequest(message: .with { $0.limit = limit }, metadata: metadata(token)),
            options: options
        ) { response in
            do {
                for try await event in response.messages { box.append(event) }
                return nil
            } catch let error as RPCError {
                return end(of: error)
            }
        }
    }

    /// 收尾的状态:码按数值写成 gRPC 的名字;reason 取 ErrorInfo 里的(conversation_switched / stream_cancelled)
    nonisolated private static func end(of error: RPCError) -> StreamEnd {
        var reason = String(error.message.prefix(while: { $0 != ":" }))
        if let status = try? error.unpackGoogleRPCStatus(),
           let info = status.details.compactMap(\.errorInfo).first {
            reason = info.reason
        }
        return StreamEnd(code: codeNames[error.code.rawValue] ?? "UNKNOWN(\(error.code.rawValue))", reason: reason)
    }

    /// 事件收集箱(转发闭包往里放,测试在主线程上读)
    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Vela_Remote_V1_ConversationEvent] = []

        func append(_ event: Vela_Remote_V1_ConversationEvent) {
            lock.withLock { stored.append(event) }
        }

        var count: Int { lock.withLock { stored.count } }

        /// 收到的全部
        var events: [Vela_Remote_V1_ConversationEvent] { lock.withLock { stored } }
    }

    // MARK: - 文件的形状

    /// 夹具文件:{scenario, limit, steps:[{note, open?, events, history?, stream_ended?, after}]}。
    /// 事件、请求与回复是契约消息的 proto3 JSON(给人看的;缺省值不写、int64 写成字符串),旁边各带一份
    /// 序列化后的 base64(`*_b64`):Android 端没有 proto3 JSON 的解析库,读这一份;两份出自同一条消息
    private static func tree(from steps: [Step]) throws -> [String: Any] {
        var names = Names()
        return [
            "scenario": "phone-conversation",
            "limit": Int(limit),
            "steps": try steps.map { step in
                var tree: [String: Any] = ["note": step.note, "after": after(step.after, names: &names)]
                if let open = step.open { tree["open"] = ["limit": Int(open)] }
                let events = step.events.map { names.event($0) }
                tree["events"] = try events.map { try object($0) }
                tree["events_b64"] = try events.map { try base64($0) }
                if let history = step.history {
                    var request = history.request
                    request.generation = names.generation(request.generation)
                    tree["history"] = [
                        "request": try object(request), "reply": try object(history.reply),
                        "request_b64": try base64(request), "reply_b64": try base64(history.reply),
                    ]
                }
                if let end = step.streamEnded {
                    tree["stream_ended"] = ["code": end.code, "reason": end.reason]
                }
                return tree
            },
        ]
    }

    /// 手机此刻应有的列表:行只记行号(行的内容只在服务端产生,客户端不改)
    private static func after(_ phone: Phone, names: inout Names) -> [String: Any] {
        var tree: [String: Any] = [
            "generation": names.generation(phone.generation).conversationID,
            "row_ids": phone.rows.map(\.id),
            "more": phone.more,
            "draft": NSNull(),
            "running": phone.running,
            "permission_mode": phone.permissionMode.rawValue,
            "effort": phone.effort.rawValue,
        ]
        if let draft = phone.draft { tree["draft"] = ["id": draft.id, "text": draft.text] }
        return tree
    }

    private static func stepTrees(_ value: Any?) throws -> [[String: Any]] {
        try #require(value as? [[String: Any]], "夹具文件的 steps 应是对象数组")
    }

    /// 随机编号换成固定占位:本次启动的编号;会话编号按首次出现的次序记成 c1、c2 …
    private struct Names {
        private var conversations: [String: String] = [:]

        mutating func generation(_ generation: Vela_Remote_V1_Generation) -> Vela_Remote_V1_Generation {
            .with {
                $0.bootID = "boot-1"
                let id = generation.conversationID
                if !id.isEmpty {
                    if conversations[id] == nil { conversations[id] = "c\(conversations.count + 1)" }
                    $0.conversationID = conversations[id]!
                }
            }
        }

        mutating func event(_ event: Vela_Remote_V1_ConversationEvent) -> Vela_Remote_V1_ConversationEvent {
            guard case .snapshot(var snapshot) = event.kind else { return event }
            snapshot.generation = generation(snapshot.generation)
            return .with { $0.snapshot = snapshot }
        }
    }

    /// 契约消息 → JSON 对象树(经 proto3 JSON 文本)
    nonisolated private static func object<M: SwiftProtobuf.Message>(_ message: M) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(message.jsonString().utf8))
    }

    /// 契约消息 → 序列化后的 base64(Android 端读这一份)
    nonisolated private static func base64<M: SwiftProtobuf.Message>(_ message: M) throws -> String {
        try message.serializedData().base64EncodedString()
    }
}
