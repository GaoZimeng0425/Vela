import Foundation
import SessionCore
import Testing
import TestWaits
@testable import AgentCore

/// 一步执行多个调用(ADR-0026 第 7 节)与出错兜底(4.2、4.3)在循环里的行为。
/// 对照样本(`LoopGoldenTests`)里放不进这里的:同时跑的那一批谁先执行完由调度定,
/// 这里用能排先后顺序的替身(`HoldTools`)测。行为退化时循环可能一直等放行,所以两道保险:循环跑在测试的子任务里
/// (`async let`,测试被取消时循环跟着取消、替身收到取消后放行),套件带 1 分钟的时限——退化了一分钟内报红,
/// 不是挂死(反向验证时两处都是这么卡住的)
@Suite("循环:一步多个调用与出错兜底", .timeLimit(.minutes(1)))
struct LoopBatchTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    /// 能排先后顺序的工具:每个调用进来先登记、等 `release` 才返回(**用到它的测试必须放行,否则循环一直等**)。
    /// `failing` 里的回失败,`denying` 里的抛放行被拒,`cancellable` 里的被取消时抛取消。记下执行完的先后
    final class HoldTools: ToolExecuting, @unchecked Sendable {
        let specs: [ToolSpec]
        private let lock = NSLock()
        private var held: [String: CheckedContinuation<Void, Never>] = [:]
        private var cancelled: Set<String> = []
        private var order: [String] = []
        var failing: Set<String> = []
        var denying: [String: String] = [:]
        var cancellable: Set<String> = []

        init(parallel: [String] = [], calm: [String] = [], fresh: [String] = []) {
            let declared: [(String, Bool, Bool)] = parallel.map { ($0, false, true) } + calm.map { ($0, false, false) } + fresh.map { ($0, true, false) }
            specs = declared.map {
                ToolSpec(name: $0.0, description: $0.0, parameters: [], needsFreshObservation: $0.1, runsConcurrently: $0.2)
            }
        }

        func execute(_ call: ToolCall) async throws -> ToolResult {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // 登记前就已被取消:登记的同时放行,不留一个没人放的等待
                    let resumeNow = lock.withLock { () -> Bool in
                        if Task.isCancelled {
                            cancelled.insert(call.id)
                            return true
                        }
                        held[call.id] = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                self.cancel(call.id)
            }
            let wasCancelled = lock.withLock { cancelled.remove(call.id) != nil }
            if wasCancelled, cancellable.contains(call.name) { throw CancellationError() }
            if let reason = denying[call.name] { throw GateDenied(reason: reason) }
            lock.withLock { order.append(call.id) }
            return failing.contains(call.name) ? .failure("\(call.id) 没干成") : .success("\(call.id) 完成")
        }

        /// 取消一个等着的调用:照旧走完(除非它声明了被取消时抛取消)
        private func cancel(_ id: String) {
            let continuation = lock.withLock {
                cancelled.insert(id)
                return held.removeValue(forKey: id)
            }
            continuation?.resume()
        }

        func release(_ ids: String...) {
            let continuations = lock.withLock { ids.compactMap { held.removeValue(forKey: $0) } }
            continuations.forEach { $0.resume() }
        }

        /// 等到这些调用都已经进来(在等放行)就 true;等 5 秒还没到 false(到点报红,不再等下去)
        func waitStarted(_ ids: [String], sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
            await TestWaits.until(sourceLocation: sourceLocation) { lock.withLock { ids.allSatisfy { held[$0] != nil } } }
        }

        var started: [String] { lock.withLock { held.keys.sorted() } }
        var finishedOrder: [String] { lock.withLock { order } }
    }

    /// 吐一段字后一直等,直到被取消(取消时以抛错结束流)
    final class HaltingModel: LanguageModel, @unchecked Sendable {
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            AsyncThrowingStream { continuation in
                let task = Task {
                    continuation.yield(.textDelta("我先"))
                    try? await Task.sleep(for: .seconds(60))
                    continuation.finish(throwing: CancellationError())
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    /// 等放行的替身:问到几个、什么时候答
    final class HoldingApprover: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var waiters: [CheckedContinuation<Approval, Never>] = []

        func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    count += 1
                    waiters.append(continuation)
                }
            }
        }

        var asked: Int { lock.withLock { count } }

        /// 把在等的都答了
        func answer(_ approval: Approval) {
            let all = lock.withLock {
                let held = waiters
                waiters = []
                return held
            }
            all.forEach { $0.resume(returning: approval) }
        }
    }

    final class Decisions: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [GateDecision] = []
        func note(_ decision: GateDecision) { lock.withLock { items.append(decision) } }
        var all: [GateDecision] { lock.withLock { items } }
    }

    private typealias Trail = LoopEventsTests.Trail

    /// 这些剧本开头的那句话
    private static let task = [OpeningInput(id: nil, text: "任务")]

    private func results(_ session: SessionLog) -> [(id: String, result: ToolResult)] {
        session.toolResults.map { ($0.id, $0.result) }
    }

    private func replies(_ session: SessionLog) -> [AssistantMessage] {
        session.loggedItems.compactMap { if case .assistant(let message) = $0 { message } else { nil } }
    }

    /// 一条回复里发这几个调用
    private func beat(_ tools: [String], ids: [String]) -> ScriptedBeat {
        ScriptedBeat(reply: AssistantMessage(text: "", calls: zip(ids, tools).map { ToolCall(id: $0, name: $1, args: [:]) }))
    }

    /// 照生产里的接法挂内置挂钩,另记「执行完」的先后
    private func events(finished: Trail? = nil) -> LoopEvents {
        let events = LoopEvents()
        SpinDetection(events)
        CallRule(events)
        if let finished { events.on("记执行完") { (event: ToolFinished) in finished.note(event.call.id) } }
        return events
    }

    /// 等到条件成立(最多 5 秒,到点报红记在调用处)
    private func until(_ condition: @Sendable () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await TestWaits.until(sourceLocation: sourceLocation, condition)
    }

    // MARK: - 一步多个调用

    @Test("能同时跑的调用一批同时执行:三个都进去了才放行;执行完的先后随放行,入账仍是模型给的顺序")
    func runsTogether() async throws {
        let tools = HoldTools(parallel: ["look", "read_image"])
        let model = ScriptedLoopModel([beat(["look", "read_image", "look"], ids: ["a", "b", "c"]), .say("好")])
        let finished = Trail()
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", events: events(finished: finished))
        let session = try makeSession()
        async let done = loop.run(session, opening: Self.task) // 子任务:测试到时限被取消时循环跟着取消
        let started = await tools.waitStarted(["a", "b", "c"])
        #expect(started)
        // 放行一个、等它执行完、再放下一个:一起放行的话谁先跑完由调度定,机器忙时先后会翻
        for id in ["c", "b", "a"] {
            tools.release(id)
            #expect(await until { finished.all.last == id }, "放行后没有及时执行完: \(id)")
        }
        let outcome = try await done
        #expect(tools.finishedOrder == ["c", "b", "a"])
        #expect(finished.all == ["c", "b", "a"])
        let paired = results(session)
        #expect(paired.map(\.id) == ["a", "b", "c"])
        #expect(paired.map(\.result.detail) == ["a 完成", "b 完成", "c 完成"])
        #expect(outcome.finalText == "好")
    }

    @Test("同时最多 10 个:第 11 个等前面有人做完才进去")
    func limitTen() async throws {
        // 两个只读工具交替着发:同一个调用连着发到第 4 次会被空转识别拦下,与同时跑的上限无关
        let ids = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"]
        let tools = HoldTools(parallel: ["look", "read_image"])
        let model = ScriptedLoopModel([beat(ids.indices.map { $0.isMultiple(of: 2) ? "look" : "read_image" }, ids: ids), .say("好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", events: events())
        let session = try makeSession()
        async let done = loop.run(session, opening: Self.task) // 子任务:测试到时限被取消时循环跟着取消
        let first = await tools.waitStarted(Array(ids.prefix(10)))
        #expect(first)
        #expect(tools.started == Array(ids.prefix(10))) // 第 11 个还在排队
        tools.release("a")
        let eleventh = await tools.waitStarted(["k"])
        #expect(eleventh)
        #expect(tools.started == Array(ids[1...10])) // 第 12 个还在排队
        tools.release("b")
        let twelfth = await tools.waitStarted(["l"])
        #expect(twelfth)
        tools.release("c", "d", "e", "f", "g", "h", "i", "j", "k", "l")
        _ = try await done
        #expect(results(session).map(\.id) == ids)
    }

    @Test("排在会改屏幕的动作后面的不执行;它前面的照常执行,一批回来才轮到它")
    func screenActionEndsTheStep() async throws {
        let tools = HoldTools(parallel: ["look"], fresh: ["click"])
        let model = ScriptedLoopModel([beat(["look", "click", "look"], ids: ["a", "b", "c"]), .say("好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", events: events())
        let session = try makeSession()
        async let done = loop.run(session, opening: Self.task) // 子任务:测试到时限被取消时循环跟着取消
        let aStarted = await tools.waitStarted(["a"])
        #expect(aStarted)
        #expect(tools.started == ["a"]) // 会改屏幕的 b 要等 a 那一批回来
        tools.release("a")
        let bStarted = await tools.waitStarted(["b"])
        #expect(bStarted)
        tools.release("b")
        _ = try await done
        let paired = results(session)
        #expect(paired.map(\.id) == ["a", "b", "c"])
        #expect(paired[0].result == .success("a 完成"))
        #expect(paired[1].result == .success("b 完成"))
        #expect(paired[2].result == ToolResult(effect: .refused, detail: "未执行:一步只做一个会改屏幕的动作"))
    }

    @Test("同批里一个失败不拦其余的;「最后一个工具成没成功」按模型给的顺序看最后一个")
    func failureDoesNotBlock() async throws {
        let tools = HoldTools(parallel: ["look", "read_image"])
        tools.failing = ["read_image"]
        let model = ScriptedLoopModel([beat(["read_image", "look"], ids: ["a", "b"]), .say("好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", events: events())
        let session = try makeSession()
        async let done = loop.run(session, opening: Self.task) // 子任务:测试到时限被取消时循环跟着取消
        let started = await tools.waitStarted(["a", "b"])
        #expect(started)
        tools.release("a", "b")
        let outcome = try await done
        #expect(results(session).map(\.result) == [.failure("a 没干成"), .success("b 完成")])
        #expect(outcome.lastToolOK) // 按顺序最后一个(look)成功了
        #expect(outcome.finalText == "好")
    }

    @Test("同批里一个放行被拒:整批收场。已经回来的真结果入账,其余补配对;账上仍是模型给的顺序")
    func deniedInBatch() async throws {
        let tools = HoldTools(parallel: ["read_image", "look", "list_apps"])
        tools.denying = ["read_image": "把这张图片发给视觉模型识别?"]
        tools.cancellable = ["look"]
        let model = ScriptedLoopModel([beat(["read_image", "look", "list_apps"], ids: ["a", "b", "c"])])
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", events: events())
        let session = try makeSession()
        async let done = loop.run(session, opening: Self.task) // 子任务:测试到时限被取消时循环跟着取消
        let started = await tools.waitStarted(["a", "b", "c"])
        #expect(started)
        tools.release("c") // c 先做完
        tools.release("a") // a 被拒 → b 还在跑,取消
        do {
            _ = try await done
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "放行被拒")
            #expect(aborted.underlying is GateDenied)
            let paired = results(session)
            #expect(paired.map(\.id) == ["a", "b", "c"])
            #expect(paired.map(\.result.detail) == ["已取消:放行被拒——把这张图片发给视觉模型识别?", "已取消:会话被打断", "c 完成"])
        }
    }

    @Test("同批里出了要中止的错:还在排队的不再开始,各补一条配对")
    func queuedCallsDoNotStartAfterAbort() async throws {
        let ids = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"]
        let tools = HoldTools(parallel: ["look", "read_image", "list_apps"])
        tools.denying = ["read_image": "把这张图片发给视觉模型识别?"]
        // 第 4 个(d)是读图,其余两样交替着发(同一个调用连着发到第 4 次会被空转识别拦下)
        let model = ScriptedLoopModel([beat(ids.indices.map { $0 == 3 ? "read_image" : $0.isMultiple(of: 2) ? "look" : "list_apps" }, ids: ids)])
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", events: events())
        let session = try makeSession()
        async let done = loop.run(session, opening: Self.task) // 子任务:测试到时限被取消时循环跟着取消
        let started = await tools.waitStarted(Array(ids.prefix(10)))
        #expect(started)
        tools.release("d") // d 被拒:这一批收场;k、l 还在排队
        do {
            _ = try await done
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "放行被拒")
            // 在跑的被取消后照旧走完(没声明被取消时抛),真结果入账;k、l 没开始
            #expect(Set(tools.finishedOrder) == Set(ids.prefix(10)).subtracting(["d"]))
            let paired = results(session)
            #expect(paired.map(\.id) == ids)
            #expect(paired[0].result == .success("a 完成"))
            #expect(paired[3].result.detail == "已取消:放行被拒——把这张图片发给视觉模型识别?")
            #expect(paired[10].result.detail == "已取消:会话被打断")
            #expect(paired[11].result.detail == "已取消:会话被打断")
        }
    }

    @Test("调用规则:按目录声明定处置;目录里没有的工具按默认(要看最新屏幕、不能并行)")
    func callRuleDeclarations() async throws {
        let events = LoopEvents()
        CallRule(events)
        let names = ["look", "find_control", "click", "read_image", "list_apps"]
        let calls = names.map { ToolCall(id: $0, name: $0) }
        let parallel = CallDeclaration(needsFreshObservation: false, runsConcurrently: true)
        let calm = CallDeclaration(needsFreshObservation: false, runsConcurrently: false)
        let plan = try await events.emit(PlanCalls(step: 1, calls: calls, declarations: [parallel, calm, .unknown, parallel, parallel]))
        #expect(plan.verdicts[0] == .runTogether)
        #expect(plan.verdicts[1] == .run)
        #expect(plan.verdicts[2] == .run) // 会改屏幕的动作:执行它
        let skipped = ToolResult(effect: .refused, detail: "未执行:一步只做一个会改屏幕的动作")
        #expect(plan.verdicts[3] == .skip(skipped)) // 排在它后面的不执行
        #expect(plan.verdicts[4] == .skip(skipped))
        // 声明没带的按目录里查不到的算:要看最新屏幕、不能并行
        let bare = try await events.emit(PlanCalls(step: 1, calls: [calls[0], calls[4]]))
        #expect(bare.verdicts[0] == .run && bare.verdicts[1] == .skip(skipped))
    }

    // MARK: - 输出被截断 / 被打断 / 用量 / 重试

    @Test("输出被截断:已写的文字入账,调用全部不留(丢了几条记在结局里),这一轮按「输出被截断」收尾,不再发请求")
    func truncatedEndsTurn() async throws {
        let call = ToolCall(id: "a", name: "click", args: [:])
        let model = ScriptedLoopModel([.truncated(AssistantMessage(text: "写到一半", calls: [call]), deltas: ["写", "到"]), .say("不该到这里")])
        let loopEvents = events()
        let endings = Trail()
        loopEvents.on("记收尾原因") { (event: TurnWillEnd) -> TurnEndDecision in
            endings.note("\(event.reason)")
            return .noOpinion
        }
        let loop = AgentLoop(model: model, tools: HoldTools(fresh: ["click"]), sensors: nil, system: "sys", events: loopEvents)
        let session = try makeSession()
        let outcome = try await loop.run(session, opening: Self.task)
        #expect(outcome.truncated)
        #expect(outcome.droppedCalls == 1)
        #expect(outcome.finalText == "写到一半")
        #expect(!outcome.stuck && !outcome.hitStepLimit)
        #expect(results(session).isEmpty)
        #expect(replies(session) == [AssistantMessage(text: "写到一半")])
        #expect(model.requests.count == 1)
        #expect(endings.all == ["truncated"])
        if case .turnEnd(let end)? = session.events(of: "turn/end").last?.data { #expect(end.reason == .maxTokens) }
    }

    @Test("收尾那一问自己被截断:结局不变,收尾文字照常入账")
    func truncatedWrapUpKeepsEnding() async throws {
        let model = ScriptedLoopModel([.call("c1", "click"), .truncated(AssistantMessage(text: "做到一半就"), deltas: ["做"])])
        let loopEvents = events()
        loopEvents.on("收尾一问") { (event: TurnWillEnd) -> TurnEndDecision in
            event.reason == .stepLimit ? .onceMore(tail: TailAddition(perStep: ["请写明进展"])) : .noOpinion
        }
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: ["click"]), sensors: nil, system: "sys", maxSteps: 1, events: loopEvents)
        let outcome = try await loop.run(try makeSession(), opening: Self.task)
        #expect(outcome.hitStepLimit)
        #expect(!outcome.truncated)
        #expect(outcome.finalText == "做到一半就")
        #expect(model.requests.count == 2)
        #expect(model.requests.last?.tools.isEmpty == true) // 收尾那次不带工具
    }

    @Test("被打断时已说出的文字入账:只含文字、带「被打断」标记;下一次请求带着它")
    func interruptedSpeechIsRecorded() async throws {
        let loopEvents = events()
        let deltas = Trail()
        loopEvents.on("记文字") { (event: TextDelta) in deltas.note(event.text) }
        let loop = AgentLoop(model: HaltingModel(), tools: HoldTools(), sensors: nil, system: "sys", events: loopEvents)
        let session = try makeSession()
        let run = Task { try await loop.run(session, opening: Self.task) } // 这一条要中途自己取消,用独立的任务
        let spoke = await until { !deltas.all.isEmpty }
        #expect(spoke)
        run.cancel()
        do {
            _ = try await TestWaits.result(run)
            Issue.record("应当被打断")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "打断")
        }
        let spoken = session.events(of: "assistant/message").last
        guard case .assistantMessage(let data)? = spoken?.data else {
            Issue.record("没有入账的半句")
            return
        }
        #expect(SessionRequestAssembly.reply(from: data.message.content) == AssistantMessage(text: "我先"))
        #expect(data.interrupted == true)
        // 下一次请求带着那半句:模型看得到自己说到哪
        let next = ScriptedLoopModel([.say("接着说")])
        _ = try await AgentLoop(model: next, tools: HoldTools(), sensors: nil, system: "sys", events: events()).run(session)
        #expect(next.requests.first?.items.contains(.assistant(AssistantMessage(text: "我先"))) == true)
    }

    @Test("接口回报了用量:随回复入账;没回报的是空")
    func usageOnLedger() async throws {
        var first = ScriptedBeat.call("c1", "click")
        first.usage = TokenUsage(input: 2_400, output: 80, cachedInput: 2_100)
        let model = ScriptedLoopModel([first, .say("好")])
        // 这里的工具立刻返回(`HoldTools` 要等放行,用在这里会一直等)
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: ["click"]), sensors: nil, system: "sys", events: events())
        let session = try makeSession()
        _ = try await loop.run(session, opening: Self.task)
        let replies = session.events(of: "assistant/message").compactMap { event -> SessionCore.AssistantMessageData? in
            if case .assistantMessage(let data) = event.data { return data }
            return nil
        }
        #expect(replies.count == 2)
        #expect(replies[0].usage.map(SessionRequestAssembly.usage) == TokenUsage(input: 2_400, output: 80, cachedInput: 2_100))
        #expect(replies[1].usage == nil)
        #expect(replies.allSatisfy { $0.interrupted != true })
    }

    @Test("吐了字之后断流:重试,只记完整的回复(那一半不入账);重发前再发一次「思考中」,界面据此清掉草稿")
    func retryRecordsOnlyCompleteReply() async throws {
        var broke = ScriptedBeat(failure: ModelStreamIncomplete())
        broke.deltas = ["吐了", "一半"]
        let loopEvents = events()
        let trail = EventTrail().register(on: loopEvents)
        let failures = Trail()
        loopEvents.on("重试") { [failures] (event: RequestDidFail) -> RetryDecision in
            failures.note(event.error is ModelStreamIncomplete ? "断流" : "别的错")
            return .retry(after: .zero)
        }
        let model = ScriptedLoopModel([broke, .say("完整", deltas: ["完", "整"])])
        let loop = AgentLoop(model: model, tools: HoldTools(fresh: ["click"]), sensors: nil, system: "sys", events: loopEvents)
        let session = try makeSession()
        _ = try await loop.run(session, opening: Self.task)
        #expect(failures.all == ["断流"])
        #expect(replies(session) == [AssistantMessage(text: "完整")])
        // 吐了一半的那次不入回复,记一次没产出消息的尝试
        #expect(session.events(of: "assistant/attempt").count == 1)
        #expect(model.requests.count == 2)
        #expect(trail.all.filter { $0 == "agent/assistant-stream-start" }.count == 2)
    }

    // MARK: - 门控与空转识别

    @Test("同一条放行规则并发到达:只问一次,其余等那一份的回答,按「这次运行里放行过」记")
    func gateAsksOncePerRule() async throws {
        let tools = HoldTools(calm: ["quit_app"])
        let approver = HoldingApprover()
        let decisions = Decisions()
        let gate = GatedExecutor(inner: tools, gate: RuleTableGateKeeper(), approver: approver, frontmostBundleID: { nil },
                                 onDecision: { decisions.note($0) })
        async let first = gate.execute(ToolCall(id: "a", name: "quit_app", args: ["name": "Safari"]))
        async let second = gate.execute(ToolCall(id: "b", name: "quit_app", args: ["name": "Safari"]))
        try await Task.sleep(for: .milliseconds(200))
        #expect(approver.asked == 1) // 同一条规则只弹一张卡
        approver.answer(.allowed)
        let both = await tools.waitStarted(["a", "b"]) // 放行之后两个调用才走到工具
        #expect(both)
        tools.release("a", "b")
        _ = try await (first, second)
        #expect(Set(tools.finishedOrder) == ["a", "b"])
        #expect(decisions.all.map(\.outcome).sorted { "\($0)" < "\($1)" } == [.approved, .remembered])
    }

    @Test("撤下:等同一份回答的调用拿到同样的「没有执行」,不中止、不记成放行过")
    func withdrawnReachesWaiters() async throws {
        let tools = HoldTools(calm: ["quit_app"])
        let approver = HoldingApprover()
        let decisions = Decisions()
        let gate = GatedExecutor(inner: tools, gate: RuleTableGateKeeper(), approver: approver, frontmostBundleID: { nil },
                                 onDecision: { decisions.note($0) })
        async let first = gate.execute(ToolCall(id: "a", name: "quit_app", args: ["name": "Safari"]))
        async let second = gate.execute(ToolCall(id: "b", name: "quit_app", args: ["name": "Safari"]))
        try await Task.sleep(for: .milliseconds(200))
        approver.answer(.withdrawn)
        let results = try await [first, second]
        #expect(results.allSatisfy { !$0.ok && $0.effect == .refused && $0.detail.hasPrefix("未执行:") })
        #expect(tools.finishedOrder.isEmpty)
        #expect(decisions.all.map(\.outcome) == [.withdrawn, .withdrawn])
        // 撤下的不记成放行过:再调用还要问
        async let again = gate.execute(ToolCall(id: "c", name: "quit_app", args: ["name": "Safari"]))
        try await Task.sleep(for: .milliseconds(200))
        #expect(approver.asked == 2)
        approver.answer(.withdrawn)
        _ = try await again
    }

    @Test("空转识别:同参数重复执行到第 3 次,第 4 次拦下;换了调用、或读进用户的话,从零重数")
    func spinRepeat() async throws {
        let events = LoopEvents()
        SpinDetection(events)
        try await events.emit(RunDidStart(stepLimit: 30))
        let again = ToolCall(id: "c", name: "click", args: ["x": "1"])
        let other = ToolCall(id: "d", name: "look", args: [:])
        func ran(_ call: ToolCall) -> CallOutcome { CallOutcome(call: call, result: .success("完成"), delivered: true) }
        func planned(_ calls: [ToolCall]) async throws -> [Int: CallVerdict] {
            try await events.emit(PlanCalls(step: 1, calls: calls)).verdicts
        }
        func boundary(_ previous: [CallOutcome]) async throws -> StepDecision {
            try await events.emit(StepBoundary(step: 1, stepLimit: 30, previous: previous, hasSteer: false))
        }
        for _ in 0..<3 {
            let verdicts = try await planned([again])
            #expect(verdicts.isEmpty)
            let decision = try await boundary([ran(again)])
            #expect(decision == .noOpinion)
        }
        let blocked = try await planned([again]) // 第 4 次:拦下
        #expect(blocked.count == 1)
        guard case .skip(let refusal)? = blocked[0] else {
            Issue.record("第 4 次应当拦下")
            return
        }
        #expect(refusal.effect == .refused)
        #expect(refusal.detail.contains("已连续执行 3 次"))
        // 换了调用:从零重数
        _ = try await boundary([ran(other)])
        let afterOther = try await planned([again])
        #expect(afterOther.isEmpty)
        // 读进用户的话:从零重数
        let added = try await events.emit(InputDidArrive(text: "换个做法", id: "s", seq: 9, opening: false))
        #expect(added == .noOpinion)
        _ = try await boundary([ran(again)])
        let afterSteer = try await planned([again, again])
        #expect(afterSteer.isEmpty)
    }
}
