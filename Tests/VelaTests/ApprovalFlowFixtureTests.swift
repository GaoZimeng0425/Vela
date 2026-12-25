import AgentCore
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import RemoteBridge
import RemoteBridgeProto
import SwiftProtobuf
import TaskBoard
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 跨端对账的夹具(ADR-0036 第 5 步):Mac 端用真的放行中心、真的数据源(接真账本读任务卡)、
/// 真的服务端与真的客户端(只绑回环),在一个固定的场景里把放行流会下发的全部内容(首条整份、
/// 挂出与结局、第二条流中途打开、停机收尾)存成 `proto/vela/remote/v1/testdata/approvals.json`;
/// Android 端的测试读同一份,逐条喂给它的归约、与每一步的 `after` 比对。两端的客户端规矩各按契约
/// (approvals.proto)实现一遍,在夹具上碰面。经 `Answer` 的回答是一元调用、不带内容,不在这里
/// (它的效果经流上的 resolved 进样例);平时这条测试重跑场景,与文件逐步逐条比,对不上就红
/// (Mac 端的行为有意变了才重录);带 `VELA_WRITE_APPROVAL_FIXTURE=1` 时重写文件。
/// 请求编号是本次启动随机的 UUID,写盘前换成固定占位(r1、r2 …);卡上的挂出/到点时刻取自墙钟,
/// 同样写盘前定住。放行时限拨到 2 秒:超时那一步真等它到点,其余各步都在时限内收场。
@MainActor
@Suite("ApprovalFlowFixture", .timeLimit(.minutes(2)))
struct ApprovalFlowFixtureTests {
    private typealias Client = Vela_Remote_V1_ApprovalService.Client<HTTP2ClientTransport.Posix>
    // 录制的共用件在 RemoteFixtureRecording(三个录制测试共用)
    private typealias StreamEnd = RemoteFixtureRecording.StreamEnd
    private typealias EventBox = RemoteFixtureRecording.EventBox<Vela_Remote_V1_ApprovalEvent>

    private static let fixturePath = "proto/vela/remote/v1/testdata/approvals.json"
    private nonisolated static let token = "test-token"
    /// 放行时限(毫秒;测试拨小,写盘时按它定住 deadline − created)
    private nonisolated static let timeoutMs: Int64 = 2_000

    // MARK: - 场景

    @Test("放行流的夹具:重跑场景,与 proto/vela/remote/v1/testdata/approvals.json 逐步一致")
    func recordedFlowMatchesTheFixture() async throws {
        let steps = try await recordScenario()
        try RemoteFixtureRecording.writeOrCompare(
            try Self.tree(from: steps), fixturePath: Self.fixturePath, envKey: "VELA_WRITE_APPROVAL_FIXTURE")
    }

    /// 跑一遍场景,记下每一步手机收到的内容
    private func recordScenario() async throws -> [Step] {
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        // 真账本:干活 Agent 那张任务卡在册(卡上的说明与类型读得出)
        let ledger = TaskLedger(appSource: "test")
        try ledger.apply(TaskBoardEvent(
            seq: 1, type: "task.desktop", subject: "t-1", source: "main", recordedAt: 1_000,
            body: Data(#"{"instruction":"整理下载目录"}"#.utf8)))
        let approvals = TaskCardApprover(timeout: .milliseconds(Self.timeoutMs))
        let source = PhoneApprovalSource(approvals: approvals, taskCard: { [ledger] taskID in
            ledger.card(taskID: taskID).map { ($0.instruction, $0.kind) }
        })
        let service = RemoteApprovalService(source: source, now: { clock.read })
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0, services: [service],
            auth: AuthServerInterceptor.Config(token: Self.token, admission: RemoteNetwork.loopback.admission))
        defer { server.stop() }
        let run = Run(approvals: approvals, source: source, clock: clock, server: server)
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: server.port), transportSecurity: .plaintext)
        ) { client in
            try await run.play(Client(wrapping: client))
        }
        return run.steps
    }

    // MARK: - 一步的记录、手机上的放行状态

    /// 一步的记录
    private struct Step {
        var note: String
        /// 这一步开了第一条流(首条整份在 events[0])
        var open = false
        /// 这一步开了第二条流(首条整份在 events_2[0])
        var open2 = false
        var events: [Vela_Remote_V1_ApprovalEvent] = []
        var events2: [Vela_Remote_V1_ApprovalEvent] = []
        /// 这一步流收尾了(状态码与 ErrorInfo 的 reason)
        var streamEnded: StreamEnd?
        var streamEnded2: StreamEnd?
        /// 这一步之后手机应有的放行状态
        var after: Phone
    }

    /// 手机上的放行状态:按契约注释里的客户端规矩收事件(与 Android 端的归约各写各的,在夹具上碰面)
    private struct Phone: Equatable {
        /// 在等的卡,按挂出先后
        var pending: [Vela_Remote_V1_ApprovalRequest] = []
        /// 结了的卡带结局(客户端撤卡后把结局那句话留着展示)
        var endings: [Vela_Remote_V1_ApprovalResolved] = []

        mutating func apply(_ event: Vela_Remote_V1_ApprovalEvent) {
            switch event.kind {
            case .snapshot(let snapshot):
                // 整份替换:手里不再挂着的卡据此撤掉
                pending = Array(snapshot.pending)
            case .pending(let card):
                // 按编号加卡(同编号原位替换,不挤乱挂出先后)
                if let at = pending.firstIndex(where: { $0.requestID == card.requestID }) {
                    pending[at] = card
                } else {
                    pending.append(card)
                }
            case .resolved(let resolved):
                // 按编号撤卡;手里没有这张卡(别处先答完、快照还没到)就忽略
                guard let at = pending.firstIndex(where: { $0.requestID == resolved.requestID }) else { return }
                pending.remove(at: at)
                endings.append(resolved)
            case .none:
                break
            }
        }
    }

    /// 场景的进行:每一步做一件事、等放行器落定、等服务端把这一步的事件发到两条流,记下
    @MainActor
    private final class Run {
        let approvals: TaskCardApprover
        let source: PhoneApprovalSource
        let clock: TestClock
        let server: RemoteServer
        /// 第一条流收到的事件(转发闭包往里放)
        let box = EventBox()
        /// 第二条流收到的事件
        let box2 = EventBox()
        private(set) var steps: [Step] = []
        /// 每条流自己的位置(服务端的账:这条流已派到哪条事件,客户端拿首条整份当位置)
        private var position: UInt64 = 0
        private var position2: UInt64?
        /// 手机此刻应有的放行状态(两条流各一份,开着第二条流之后两边要收敛到同一份)
        private var phone = Phone()
        private var phone2 = Phone()
        /// 在途的流:读到收尾为止
        private var stream: Task<StreamEnd?, Error>?
        private var stream2: Task<StreamEnd?, Error>?
        /// 挂着等答案的批准(运行被停那一步取消它)
        private var runs: [String: Task<Approval, Never>] = [:]

        init(approvals: TaskCardApprover, source: PhoneApprovalSource, clock: TestClock, server: RemoteServer) {
            self.approvals = approvals
            self.source = source
            self.clock = clock
            self.server = server
        }

        func play(_ client: Client) async throws {
            // 开流之前就挂着一张:干活 Agent 的任务,带命令块与可记的范围
            try await show("t-1", reason: "执行命令?\ngit status -s --long", alwaysScope: "命令头「git status」")
            try await open(client, note: "开流:首条是此刻在等的全部,已有一张挂着的卡")
            try await step("在 Mac 上放行:结局写明是 Mac 答的", until: { self.approvals.pending.isEmpty }) {
                let card = try #require(self.approvals.pending.first)
                #expect(self.approvals.answer(requestID: card.requestID, decision: .allowed, from: .mac) == .answered)
            }
            try await step("新挂一张:主 Agent 的放行,没有任务卡(说明「读不出」、没有「始终允许」)",
                           until: { self.approvals.pending.count == 1 }) {
                try await self.show("main", reason: "调用 MCP 工具?")
            }
            try await step("手机经 Answer 放行(一元调用不进样例):结局写明是手机答的",
                           until: { self.approvals.pending.isEmpty }) {
                try await self.answer(client, .allow)
            }
            try await step("新挂一张:时限拨得很短,先记下它挂出来", until: { self.approvals.pending.count == 1 }) {
                try await self.show("t-1", reason: "执行命令?\nrm -rf ~/Library/Caches/VelaFixtureDemo")
            }
            try await step("把时钟拨过时限,没人答:按拒绝收尾", until: { self.approvals.pending.isEmpty }) {
                self.clock.advance(by: 3_600)
            }
            try await step("新挂一张", until: { self.approvals.pending.count == 1 }) {
                try await self.show("t-1", reason: "执行命令?\nmake clean")
            }
            try await step("运行被停:挂着的卡立即按拒绝收尾,不白挂", until: { self.approvals.pending.isEmpty }) {
                self.runs["t-1"]?.cancel()
            }
            try await step("新挂一张:第二条流打开之前,第一条流上先有它", until: { self.approvals.pending.count == 1 }) {
                try await self.show("t-1", reason: "执行命令?\nls -la", alwaysScope: "命令头「ls」")
            }
            try await open2(client, note: "第二条流中途打开:它的首条是此刻在等的全部,与第一条此刻的一致")
            try await step("在 Mac 上放行:两条流各收各的,同一笔结局", until: { self.approvals.pending.isEmpty }) {
                let card = try #require(self.approvals.pending.first)
                #expect(self.approvals.answer(requestID: card.requestID, decision: .allowed, from: .mac) == .answered)
            }
            try await playConversationAnswers(client)
            try await ended("服务端停机:两条流各以 UNAVAILABLE(stream_cancelled) 收尾")
        }

        /// 带范围的三种卡:可「本次一直同意」的、只问一次的、含前台的合卡
        private func playConversationAnswers(_ client: Client) async throws {
            try await step("新挂一张:带「本次一直同意」的范围", until: { self.approvals.pending.count == 1 }) {
                try await self.show("t-1", ApprovalRequest(reason: "执行命令?\nmake build", conversationScope: "普通命令"))
            }
            try await step("手机答「本次一直同意」", until: { self.approvals.pending.isEmpty }) {
                try await self.answer(client, .allowConversation)
            }
            try await step("新挂一张:只问一次的卡(不出「放行」)", until: { self.approvals.pending.count == 1 }) {
                try await self.show("t-1", ApprovalRequest(
                    reason: "要用前台操作「访达」吗?会占用你的键盘鼠标,同意后这场对话里不再问",
                    conversationScope: "任何应用的前台操作", offersOnce: false))
            }
            try await step("旧手机对它答「放行」:照收,按本次同意报", until: { self.approvals.pending.isEmpty }) {
                try await self.answer(client, .allow)
            }
            try await step("新挂一张:含前台的合卡(点「放行」还会记住一部分)", until: { self.approvals.pending.count == 1 }) {
                try await self.show("t-1", ApprovalRequest(
                    reason: "要用前台操作「终端」吗?同意后这场对话里不再问;要按回车吗?",
                    conversationScope: "任何应用的前台操作、在终端里按回车。点「放行」:前台整场都同意,其余只这一次",
                    onceAlsoRemembers: true))
            }
            try await step("在 Mac 上拒绝合卡", until: { self.approvals.pending.isEmpty }) {
                let card = try #require(self.approvals.pending.first)
                #expect(self.approvals.answer(requestID: card.requestID, decision: .denied, from: .mac) == .answered)
            }
        }

        /// 手机经 Answer 答当前这张(一元调用不进样例)
        private func answer(_ client: Client, _ decision: Vela_Remote_V1_ApprovalDecision) async throws {
            let card = try #require(approvals.pending.first)
            let request = Vela_Remote_V1_AnswerApprovalRequest.with {
                $0.requestID = card.requestID
                $0.decision = decision
            }
            _ = try await client.answer(
                request: GRPCCore.ClientRequest(
                    message: request, metadata: RemoteFixtureRecording.metadata(ApprovalFlowFixtureTests.token)),
                options: RemoteFixtureRecording.options)
        }

        /// 同下,整个请求由场景给
        private func show(_ taskID: String, _ request: ApprovalRequest) async throws {
            let waiting = Task { await approvals.approver(for: taskID).approve(request) }
            runs[taskID] = waiting
            guard await TestWaits.first(of: approvals.$pending, where: { !$0.isEmpty }) != nil else {
                waiting.cancel()
                Issue.record("卡没挂出来:\(taskID)")
                throw CancellationError()
            }
        }

        /// 让一件任务挂出一张放行卡(批准的等待任务记下,运行被停那一步取消它)
        @discardableResult
        private func show(_ taskID: String, reason: String, alwaysScope: String? = nil) async throws -> String {
            let before = approvals.pending.count
            let rule = alwaysScope.map { AlwaysRule(key: "k-\(taskID)", scope: $0) }
            let waiting = Task { await approvals.approver(for: taskID).approve(reason: reason, alwaysRule: rule) }
            runs[taskID] = waiting
            guard await TestWaits.first(of: approvals.$pending, where: { $0.count == before + 1 }) != nil else {
                waiting.cancel()
                Issue.record("卡没挂出来:\(taskID)")
                throw CancellationError()
            }
            return approvals.pending.last!.requestID
        }

        /// 开一条流:首条是此刻在等的全部,手机整份接住
        private func open(_ client: Client, note: String) async throws {
            let before = box.count
            let box = self.box
            stream = Task {
                try await ApprovalFlowFixtureTests.readStream(client, token: ApprovalFlowFixtureTests.token, into: box)
            }
            #expect(await TestWaits.untilOnMain { self.box.count >= before + 1 }, "等不到首条整份")
            let first = try #require(box.events.dropFirst(before).first)
            guard case .snapshot = first.kind else {
                Issue.record("首条应是整份,实际:\(first.kind)"); return
            }
            position = source.snapshot().sequence
            phone.apply(first)
            steps.append(Step(note: note, open: true, events: [first], after: phone))
        }

        /// 开第二条流:中途打开,首条整份从它自己的位置起(此刻在等的全部)
        private func open2(_ client: Client, note: String) async throws {
            let before = box2.count
            let box2 = self.box2
            stream2 = Task {
                try await ApprovalFlowFixtureTests.readStream(client, token: ApprovalFlowFixtureTests.token, into: box2)
            }
            #expect(await TestWaits.untilOnMain { self.box2.count >= before + 1 }, "等不到第二条流的首条整份")
            let first = try #require(box2.events.dropFirst(before).first)
            guard case .snapshot = first.kind else {
                Issue.record("第二条流的首条应是整份,实际:\(first.kind)"); return
            }
            position2 = source.snapshot().sequence
            phone2.apply(first)
            // 在等的卡收敛到同一份(结局那句话是客户端自己留的展示,首条整份不带,不比)
            #expect(phone2.pending == phone.pending, "第二条流此刻应与第一条一致")
            steps.append(Step(note: note, open2: true, events2: [first], after: phone))
        }

        /// 一步:做事、等放行器落定;等服务端把这一步的事件发到各条流,记下。
        /// 每一拍按每条流自己的位置取增量、等到、对一遍,直到服务端没有可发的(服务端也这样对齐)。
        /// 数据源给的是模块内的一条增量,该发几笔按它算、内容折成契约的事件再比(发这条时的 Mac 时刻
        /// 按拨过的表,与服务端 `event(_:at:)` 的折法相同)
        private func step(_ note: String, until settled: @MainActor () -> Bool, _ body: () async throws -> Void) async throws {
            // 先记下箱子里的笔数再做事:事件可能在等「落定」的工夫就到了
            let before = box.count
            let before2 = box2.count
            try await body()
            #expect(await TestWaits.untilOnMain { settled() }, "等不到这一步在放行器上的结果:\(note)")
            var received: [Vela_Remote_V1_ApprovalEvent] = []
            var received2: [Vela_Remote_V1_ApprovalEvent] = []
            for _ in 0..<10 {
                let raw = source.events(after: position) ?? []
                let expected = raw.map { ApprovalFlowFixtureTests.contract($0, clock: clock) }
                if !expected.isEmpty {
                    let wanted = before + received.count + expected.count
                    #expect(await TestWaits.untilOnMain { self.box.count >= wanted }, "等不到这一步的事件到第一条流:\(note)")
                    let batch = Array(box.events.dropFirst(before + received.count).prefix(expected.count))
                    #expect(batch == expected, "第一条流实收的与服务端该发的不一致:\(note)")
                    received += batch
                    position = raw.last!.sequence
                }
                if let at = position2 {
                    let raw2 = source.events(after: at) ?? []
                    let expected2 = raw2.map { ApprovalFlowFixtureTests.contract($0, clock: clock) }
                    if !expected2.isEmpty {
                        let wanted = before2 + received2.count + expected2.count
                        #expect(await TestWaits.untilOnMain { self.box2.count >= wanted }, "等不到这一步的事件到第二条流:\(note)")
                        let batch = Array(box2.events.dropFirst(before2 + received2.count).prefix(expected2.count))
                        #expect(batch == expected2, "第二条流实收的与服务端该发的不一致:\(note)")
                        received2 += batch
                        position2 = raw2.last!.sequence
                    }
                }
                if expected.isEmpty && (position2 == nil || (source.events(after: position2!) ?? []).isEmpty) { break }
            }
            #expect(!received.isEmpty, "这一步什么都没变:\(note)")
            for event in received { phone.apply(event) }
            for event in received2 { phone2.apply(event) }
            if position2 != nil {
                // 第二条流开着之后,两条流收同样的事件,在等的卡收敛到同一份(结局展示各留各的,不比)
                #expect(phone2.pending == phone.pending, "两条流此刻应一致:\(note)")
            }
            steps.append(Step(note: note, events: received, events2: received2, after: phone))
            // 手机手里每张卡的内容与服务端同编号的在等的卡一致(卡只在服务端产生,客户端不改内容)
            let live = source.snapshot()
            let byID = Dictionary(live.pending.map { ($0.requestID, $0) }, uniquingKeysWith: { first, _ in first })
            #expect(phone.pending.allSatisfy { byID[$0.requestID] == $0 }, "手机手里的卡与服务端在等的对不上:\(note)")
        }

        /// 流收尾的一步:做完事等两条流都结束,记下收尾的状态;手机手里的状态不动
        private func ended(_ note: String) async throws {
            server.stop()
            guard let stream, let stream2 else {
                Issue.record("两条流都要在:\(note)"); return
            }
            let end = try await TestWaits.result(stream, within: .seconds(10))
            guard let end else {
                Issue.record("第一条流以 OK 收尾(不该发生):\(note)"); return
            }
            let end2 = try await TestWaits.result(stream2, within: .seconds(10))
            guard let end2 else {
                Issue.record("第二条流以 OK 收尾(不该发生):\(note)"); return
            }
            self.stream = nil
            self.stream2 = nil
            steps.append(Step(note: note, streamEnded: end, streamEnded2: end2, after: phone))
        }
    }

    // MARK: - 折算

    /// 模块内的一条增量 → 契约的事件,带上此刻的 Mac 时刻(与服务端 `event(_:at:)` 同一折法,
    /// 那份不公开;该发几笔的账取自数据源,内容折成契约的事件再与手机实收的比)
    private nonisolated static func contract(_ event: RemoteApprovalEvent, clock: TestClock) -> Vela_Remote_V1_ApprovalEvent {
        .with {
            switch event.kind {
            case .pending(let request): $0.pending = request
            case .resolved(let resolved): $0.resolved = resolved
            }
            $0.serverTimeMs = Int64((clock.read.timeIntervalSince1970 * 1_000).rounded())
        }
    }

    // MARK: - 客户端

    /// 一条流读到收尾为止:收到的事件放进箱子,返回收尾的状态;以 OK 收尾返回 nil(不该发生)
    private nonisolated static func readStream(
        _ approvals: Client, token: String, into box: EventBox
    ) async throws -> StreamEnd? {
        try await approvals.watch(
            request: GRPCCore.ClientRequest(
                message: Vela_Remote_V1_WatchApprovalsRequest(), metadata: RemoteFixtureRecording.metadata(token)),
            options: RemoteFixtureRecording.options
        ) { response in
            do {
                for try await event in response.messages { box.append(event) }
                return nil
            } catch let error as RPCError {
                return RemoteFixtureRecording.end(of: error)
            }
        }
    }

    // MARK: - 文件的形状

    /// 夹具文件:{scenario, steps:[{note, open?, open_2?, events, events_2, stream_ended?, stream_ended_2?, after}]}。
    /// 事件是契约消息的 proto3 JSON(给人看的;缺省值不写、int64 写成字符串),旁边各带一份序列化后的
    /// base64(`*_b64`):Android 端没有 proto3 JSON 的解析库,读这一份;两份出自同一条消息
    private static func tree(from steps: [Step]) throws -> [String: Any] {
        var names = Names(timeoutMs: timeoutMs)
        return [
            "scenario": "phone-approvals",
            "steps": try steps.map { step in
                var tree: [String: Any] = ["note": step.note, "after": after(step.after, names: &names)]
                if step.open { tree["open"] = [String: Any]() }
                if step.open2 { tree["open_2"] = [String: Any]() }
                let events = step.events.map { names.event($0) }
                tree["events"] = try events.map { try RemoteFixtureRecording.object($0) }
                tree["events_b64"] = try events.map { try RemoteFixtureRecording.base64($0) }
                let events2 = step.events2.map { names.event($0) }
                tree["events_2"] = try events2.map { try RemoteFixtureRecording.object($0) }
                tree["events_2_b64"] = try events2.map { try RemoteFixtureRecording.base64($0) }
                if let end = step.streamEnded {
                    tree["stream_ended"] = ["code": end.code, "reason": end.reason]
                }
                if let end2 = step.streamEnded2 {
                    tree["stream_ended_2"] = ["code": end2.code, "reason": end2.reason]
                }
                return tree
            },
        ]
    }

    /// 手机此刻应有的放行状态:在等的卡只记编号的占位名(卡的内容只在服务端产生,客户端不改),
    /// 结局记编号与 Mac 写的那句,外加有没有在答的
    private static func after(_ phone: Phone, names: inout Names) -> [String: Any] {
        var pending: [String] = []
        for card in phone.pending { pending.append(names.id(card.requestID)) }
        var endings: [[String: Any]] = []
        for resolved in phone.endings {
            endings.append(["request_id": names.id(resolved.requestID), "text": resolved.text])
        }
        return [
            "pending": pending,
            "endings": endings,
            "has_pending": !phone.pending.isEmpty,
        ]
    }

    /// 随机编号与墙钟时刻换成固定占位:请求编号按首次出现的次序记成 r1、r2 …;
    /// 挂出/到点时刻按占位名定住(第 n 张挂出在第 n 分钟,时限到点 = 挂出 + 时限)
    private struct Names {
        private var ids: [String: String] = [:]
        /// 放行时限(毫秒;deadline − created 按它定住)
        let timeoutMs: Int64

        init(timeoutMs: Int64) {
            self.timeoutMs = timeoutMs
        }

        mutating func id(_ requestID: String) -> String {
            if let mapped = ids[requestID] { return mapped }
            let mapped = "r\(ids.count + 1)"
            ids[requestID] = mapped
            return mapped
        }

        /// 一张挂出的卡:编号换占位,时刻按占位名定住
        mutating func card(_ card: Vela_Remote_V1_ApprovalRequest) -> Vela_Remote_V1_ApprovalRequest {
            var card = card
            let name = id(card.requestID)
            card.requestID = name
            let index = (Int(name.dropFirst()) ?? 1) - 1
            let created = 1_000_000_000 + Int64(index) * 60_000
            card.createdAtMs = created
            card.deadlineMs = created + timeoutMs
            return card
        }

        /// 一条事件:挂出的卡整张折算,结局只换编号
        mutating func event(_ original: Vela_Remote_V1_ApprovalEvent) -> Vela_Remote_V1_ApprovalEvent {
            var event = original
            switch original.kind {
            case .snapshot(let snapshot):
                var replaced = snapshot
                var pending: [Vela_Remote_V1_ApprovalRequest] = []
                for card in snapshot.pending { pending.append(self.card(card)) }
                replaced.pending = pending
                event.snapshot = replaced
            case .pending(let card):
                event.pending = self.card(card)
            case .resolved(let resolved):
                var replaced = resolved
                replaced.requestID = id(resolved.requestID)
                event.resolved = replaced
            case .none:
                break
            }
            return event
        }
    }
}
