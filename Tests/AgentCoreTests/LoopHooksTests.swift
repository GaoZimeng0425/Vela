import Foundation
import Testing
@testable import AgentCore

/// 循环上每个点的权与边(ADR-0028 第 3、4 节;第 8 节第 1 步的验收)。循环的默认行为不变由 `LoopGoldenTests` 对照样本兜着。
@Suite("循环上的挂钩")
struct LoopHooksTests {
    struct Bang: Error {}

    private typealias Trail = LoopEventsTests.Trail

    private static let screenTools = ["look", "click"]
    private let start = Conversation()

    private func users(_ log: Conversation) -> [String] {
        log.items.compactMap { if case .user(let text) = $0 { text } else { nil } }
    }

    private func results(_ log: Conversation) -> [(id: String, result: ToolResult)] {
        log.items.compactMap { if case .toolResult(let id, _, let result) = $0 { (id, result) } else { nil } }
    }

    private func requests(_ log: Conversation) throws -> [ModelRequest] {
        try log.entries.filter { $0.requestStamp != nil }.map { try log.restoredRequest(forReplySeq: $0.seq) }
    }

    private func loop(_ model: ScriptedLoopModel, events: LoopEvents, tools: [String] = screenTools, sensors: (any Sensing)? = nil,
                      maxSteps: Int = 30, maxCallsPerTurn: Int = 1, inbox: AgentInbox? = nil, compactor: any Compacting = NoCompaction()) -> AgentLoop {
        AgentLoop(model: model, tools: ScriptedTools(specs: tools), sensors: sensors, system: "sys", maxSteps: maxSteps,
                  maxCallsPerTurn: maxCallsPerTurn, inbox: inbox, compactor: compactor, events: events)
    }

    // MARK: - 二十二个事件都发到过,先后与示意一致

    private func normalTrail() async throws -> [String] {
        let inbox = AgentInbox()
        let model = ScriptedLoopModel([.call("c1", "look", text: "先看", deltas: ["先"]), .say("好了", deltas: ["好", "了"])])
        model.onStep = { step in if step == 1 { inbox.steer(InboxMessage(id: "s1", text: "插一句")) } }
        let events = LoopEvents()
        let trail = EventTrail().register(on: events)
        let outcome = try await loop(model, events: events, sensors: ScriptedScreen(), inbox: inbox)
            .run(start, opening: [OpeningInput(id: "e1", text: "任务")])
        #expect(outcome.finalText == "好了")
        return trail.all
    }

    private func failingTrail() async throws -> [String] {
        let events = LoopEvents()
        let trail = EventTrail().register(on: events)
        let model = ScriptedLoopModel([.overflow, .modelFails])
        let failing = loop(model, events: events, tools: [], sensors: ScriptedScreen(), compactor: ScriptedCompactor(slimOnOverflow: true))
        do {
            _ = try await failing.run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == LoopAborted.modelErrorReason)
            #expect(aborted.underlying is LoopGoldenTests.Boom)
        }
        return trail.all
    }

    private func blockedTrail() async throws -> [String] {
        let events = LoopEvents()
        let trail = EventTrail().register(on: events)
        events.on("拦路的") { (event: CallWillExecute) -> CallBlock in .block(detail: "拦路的拦下了 \(event.call.id)") }
        let outcome = try await loop(ScriptedLoopModel([.call("c1", "look"), .say("好")]), events: events).run(start)
        #expect(results(outcome.conversation).map(\.result) == [ToolResult(effect: .refused, detail: "拦路的拦下了 c1")])
        return trail.all
    }

    @Test("一次正常:每个点的先后与 ADR-0028 第 3 节的示意一致(「思考中」照旧在取观察之前),播报在各自入账的地方发")
    func normalRunTrail() async throws {
        let trail = try await normalTrail()
        #expect(trail == [
            "runDidStart", "inputDidArrive",
            "stepBoundary", "compactionWillRun", "thinking", "observationWillRecord", "appended",
            "requestWillSend", "requestAppended", "textDelta", "replyWillRecord", "appended",
            "planCalls", "callWillExecute", "executing", "resultWillRecord", "toolFinished", "appended",
            "stepBoundary", "inputDidArrive", "inputRead", "compactionWillRun", "thinking", "observationWillRecord", "appended",
            "requestWillSend", "textDelta", "textDelta", "replyWillRecord", "appended",
            "turnWillEnd", "turnDidEnd", "runDidEnd",
        ])
    }

    @Test("一次出错:强制压缩不问「压缩之前」,重发仍错问「请求出错后」,没人说重试按模型出错收尾;出错也发「运行结束」")
    func failingRunTrail() async throws {
        let trail = try await failingTrail()
        #expect(trail == [
            "runDidStart",
            "stepBoundary", "compactionWillRun", "thinking", "observationWillRecord", "appended",
            "requestWillSend", "requestAppended", "compactionAppended", "requestWillSend", "requestDidFail",
            "runDidEnd",
        ])
    }

    @Test("一次被拦:「调用执行前」拦下,回喂一条被拦的结果,不执行")
    func blockedRunTrail() async throws {
        let trail = try await blockedTrail()
        #expect(!trail.contains("executing"))
        #expect(!trail.contains("resultWillRecord"))
        #expect(!trail.contains("toolFinished"))
        #expect(trail.suffix(3) == ["turnWillEnd", "turnDidEnd", "runDidEnd"])
    }

    @Test("正常、出错、被拦三遍跑下来,22 个事件每个都发到过")
    func everyEventFired() async throws {
        var seen = Set<String>()
        for trail in [try await normalTrail(), try await failingTrail(), try await blockedTrail()] { seen.formUnion(trail) }
        #expect(seen == Set(EventTrail.every))
        #expect(seen.count == 22)
    }

    // MARK: - 步边界

    @Test("一轮开头的输入由循环入账:先问「用户的话进来时」,按给的顺序入账;不播报读进输入")
    func openingAppendedByLoop() async throws {
        let events = LoopEvents()
        let trail = EventTrail().register(on: events)
        let arrived = Trail()
        events.on("看进来的") { (event: InputDidArrive) -> AddedEntries in
            arrived.note("\(event.seq):\(event.id ?? "-"):\(event.text):\(event.opening)")
            return .noOpinion
        }
        let model = ScriptedLoopModel([.say("好")])
        let outcome = try await loop(model, events: events).run(start, opening: [OpeningInput(id: "e1", text: "第一句"),
                                                                                    OpeningInput(id: nil, text: "第二句")])
        #expect(Array(trail.all.prefix(3)) == ["runDidStart", "inputDidArrive", "inputDidArrive"])
        #expect(!trail.all.contains("inputRead"))
        #expect(arrived.all == ["1:e1:第一句:true", "2:-:第二句:true"])
        #expect(users(outcome.conversation) == ["第一句", "第二句"])
        #expect(Array(model.requests[0].items.prefix(2)) == [.user("第一句"), .user("第二句")])
    }

    @Test("步边界上收口:这一轮到此为止,带原因;格子里的插话不读,留给运行器")
    func boundaryEndsTurn() async throws {
        let inbox = AgentInbox()
        let model = ScriptedLoopModel([.call("c1", "look"), .call("c2", "look"), .say("不该到这")])
        model.onStep = { step in if step == 2 { inbox.steer(InboxMessage(id: "s", text: "插一句")) } }
        let events = LoopEvents()
        events.on("见好就收") { (event: StepBoundary) -> StepDecision in
            event.step == 3 ? .end(TurnEnding(stuck: false, reason: "见好就收")) : .noOpinion
        }
        let outcome = try await loop(model, events: events, inbox: inbox).run(start)
        #expect(model.requests.count == 2)
        #expect(!outcome.hitStepLimit && !outcome.stuck)
        #expect(outcome.boundaryEnding == TurnEnding(stuck: false, reason: "见好就收"))
        #expect(!users(outcome.conversation).contains("插一句"))
        #expect(inbox.hasSteer)
    }

    @Test("步边界上的收口算原地打转:结局 stuck,运行器照旧按原地打转收尾")
    func boundaryEndsStuck() async throws {
        let events = LoopEvents()
        events.on("认出空转") { (event: StepBoundary) -> StepDecision in
            event.step == 2 ? .end(TurnEnding(stuck: true, reason: "同一个调用连着重复")) : .noOpinion
        }
        let outcome = try await loop(ScriptedLoopModel([.call("c1", "look"), .say("好")]), events: events).run(start)
        #expect(outcome.stuck)
        #expect(!outcome.hitStepLimit)
        #expect(outcome.boundaryEnding?.reason == "同一个调用连着重复")
    }

    @Test("追加条目只许在三处,带是哪个挂钩加的:紧跟在那条用户的话后面,步边界上排在插队之后")
    func appendedEntries() async throws {
        let inbox = AgentInbox()
        let model = ScriptedLoopModel([.call("c1", "look"), .say("更好")])
        model.onStep = { step in if step == 1 { inbox.steer(InboxMessage(id: "s", text: "插一句")) } }
        let events = LoopEvents()
        events.on("跟着说") { (event: InputDidArrive) -> AddedEntries in AddedEntries(["跟着 \(event.text)"]) }
        events.on("边界补一句") { (event: StepBoundary) -> StepDecision in
            event.step == 2 ? StepDecision(added: AddedEntries(["边界补的"])) : .noOpinion
        }
        events.on("收尾补一句") { (_: TurnWillEnd) -> TurnEndDecision in .adding(AddedEntries(["收尾补的"])) }
        let outcome = try await loop(model, events: events, inbox: inbox).run(start, opening: [OpeningInput(id: "e1", text: "任务")])
        let log = outcome.conversation
        #expect(users(log) == ["任务", "跟着 任务", "插一句", "跟着 插一句", "边界补的", "收尾补的"])
        let hooks = log.entries.filter { if case .user = $0.item { true } else { false } }.map(\.hook)
        #expect(hooks == [nil, "跟着说", nil, "跟着说", "边界补一句", "收尾补一句"])
        #expect(try requests(log)[1].items.compactMap { if case .user(let text) = $0 { text } else { nil } }
            == ["任务", "跟着 任务", "插一句", "跟着 插一句", "边界补的"])
    }

    @Test("请求尾部加话:两种记法照老规矩,老的两段逐字不变、新加的排在同类最后;按账复原逐字相同")
    func tailAdditions() async throws {
        let events = LoopEvents().tail(ScriptedTail(["状态"]), catalog: ScriptedTail(["目录"]))
        events.on("每步一句") { (_: StepBoundary) -> StepDecision in StepDecision(tail: TailAddition(perStep: ["每步的话"])) }
        events.on("不常变的一句") { (_: StepBoundary) -> StepDecision in StepDecision(tail: TailAddition(steady: ["不常变的话"])) }
        let model = ScriptedLoopModel([.call("c1", "look"), .say("好")])
        let outcome = try await loop(model, events: events).run(start)
        let tail = "状态\n每步的话\n目录\n不常变的话"
        #expect(model.requests.map(\.runtimeContext) == [tail, tail])
        let log = outcome.conversation
        let replies = log.entries.filter { $0.requestStamp != nil }
        #expect(replies.map { $0.requestStamp?.runtimeContext } == ["状态\n每步的话", "状态\n每步的话"])
        let configs = log.entries.compactMap { if case .request(let config) = $0.kind { config } else { nil } }
        #expect(configs.count == 1)  // 不常变的没变:只记一条
        #expect(configs.first?.memoryCatalog == "目录")
        #expect(configs.first?.steadyTail == "不常变的话")
        #expect(try requests(log) == model.requests)
    }

    // MARK: - 请求前后

    @Test("请求发出前只改得了控制项:模型、工具清单、请求里的话都动不了;后面的看到前面的,控制项进请求配置")
    func controlsOnly() async throws {
        let events = LoopEvents()
        let seen = Trail()
        events.on("限输出") { (event: RequestWillSend) -> RequestControls in
            seen.note("限输出看见 \(event.controls.maxOutputTokens.map(String.init) ?? "没数")")
            return RequestControls(maxOutputTokens: 4096)
        }
        events.on("关思考") { (_: RequestWillSend) -> RequestControls in RequestControls(thinking: false) }
        let model = ScriptedLoopModel([.say("好")])
        let outcome = try await loop(model, events: events).run(start)
        let controls = RequestControls(maxOutputTokens: 4096, thinking: false)
        #expect(seen.all == ["限输出看见 没数"])
        #expect(model.requests[0].controls == controls)
        #expect(model.requests[0].system == "sys")
        #expect(model.requests[0].tools.map(\.name) == Self.screenTools)
        #expect(model.requests[0].runtimeContext == nil)
        let configs = outcome.conversation.entries.compactMap { if case .request(let config) = $0.kind { config } else { nil } }
        #expect(configs.map(\.controls) == [controls])
        #expect(try requests(outcome.conversation).map(\.controls) == [controls])
    }

    @Test("请求出错后说重试:步边界不再问,从压缩检查起重来——照常做压缩检查、重取观察;放弃就按模型出错收尾")
    func retryRedoesWholeStep() async throws {
        let events = LoopEvents()
        let trail = EventTrail().register(on: events)
        let attempts = Trail()
        events.on("重试") { (event: RequestDidFail) -> RetryDecision in
            attempts.note("\(event.attempt) \(type(of: event.error) == LoopGoldenTests.Boom.self)")
            return attempts.all.count <= 1 ? .retry(after: .zero) : .giveUp
        }
        let compactor = ScriptedCompactor()
        let model = ScriptedLoopModel([.modelFails, .call("c1", "look"), .say("好")])
        let outcome = try await loop(model, events: events, sensors: ScriptedScreen(), compactor: compactor).run(start)
        #expect(outcome.finalText == "好")
        #expect(attempts.all == ["1 true"])
        #expect(model.requests.count == 3)
        #expect(compactor.log.count == 3)
        #expect(outcome.conversation.items.filter { if case .observation = $0 { true } else { false } }.count == 3)
        #expect(trail.all.prefix(10) == [
            "runDidStart", "stepBoundary", "compactionWillRun", "thinking", "observationWillRecord", "appended",
            "requestWillSend", "requestAppended", "requestDidFail", "compactionWillRun",
        ])
        #expect(trail.all.filter { $0 == "requestDidFail" }.count == 1)
        // 两步各问一次步边界,重试的那次没有
        #expect(trail.all.filter { $0 == "stepBoundary" }.count == 2)
    }

    @Test("重试不重数上一步:连着被拦差一步到数、这一步请求出错重试后又给拦,要到下一步的步边界才收口")
    func retryDoesNotRecountPreviousStep() async throws {
        let events = LoopEvents()
        SpinDetection(events)
        events.on("拦路的") { (event: CallWillExecute) -> CallBlock in .block(detail: "拦下了 \(event.call.id)") }
        events.on("重试") { (_: RequestDidFail) -> RetryDecision in .retry(after: .zero) }
        // 前 limit - 1 步、出错的那一步(重试后)都被拦:一共 limit 步
        let limit = AgentLoop.stuckStepLimit
        var beats = (1..<limit).map { ScriptedBeat.call("c\($0)", "look") }
        beats += [.modelFails, .call("c\(limit)", "look"), .say("不该到这")]
        let model = ScriptedLoopModel(beats)
        let outcome = try await loop(model, events: events).run(start)
        #expect(outcome.stuck)
        #expect(!outcome.hitStepLimit)
        #expect(model.requests.count == limit + 1)  // 出错前 limit 次,重试那次算上
        #expect(results(outcome.conversation).count == limit)
    }

    @Test("重试不重复步边界上的加话:追加的条目只入账一条,尾部加话两次请求带的是同一段")
    func retryKeepsBoundaryAdditionsOnce() async throws {
        let events = LoopEvents()
        events.on("重试") { (_: RequestDidFail) -> RetryDecision in .retry(after: .zero) }
        events.on("边界补一句") { (_: StepBoundary) -> StepDecision in
            StepDecision(added: AddedEntries(["边界补的"]), tail: TailAddition(perStep: ["尾部"]))
        }
        let model = ScriptedLoopModel([.modelFails, .say("好")])
        let outcome = try await loop(model, events: events).run(start, opening: [OpeningInput(id: "e1", text: "任务")])
        #expect(outcome.finalText == "好")
        #expect(users(outcome.conversation) == ["任务", "边界补的"])
        #expect(model.requests.map(\.runtimeContext) == ["尾部", "尾部"])
    }

    @Test("重试的等待能被停止打断:按打断收尾")
    func retryWaitIsCancellable() async throws {
        let events = LoopEvents()
        events.on("重试") { (_: RequestDidFail) -> RetryDecision in
            withUnsafeCurrentTask { $0?.cancel() }
            return .retry(after: .seconds(60))
        }
        do {
            _ = try await loop(ScriptedLoopModel([.modelFails]), events: events).run(start)
            Issue.record("应当被打断")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "打断")
            #expect(aborted.underlying is CancellationError)
        }
    }

    @Test("重试有保险上限:挂钩永远说重试,到了上限就不再问,按模型出错收尾")
    func retryCeiling() async throws {
        let events = LoopEvents()
        let asked = Trail()
        events.on("重试") { (event: RequestDidFail) -> RetryDecision in
            asked.note(String(event.attempt))
            return .retry(after: .zero)
        }
        do {
            _ = try await loop(ScriptedLoopModel([.modelFails]), events: events).run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == LoopAborted.modelErrorReason)
        }
        // 第 1 到第上限 - 1 次尝试失败后各问了一次;第上限次失败就不问了
        #expect(asked.all.count == AgentLoop.attemptCeiling - 1)
        #expect(asked.all.first == "1")
        #expect(asked.all.last == String(AgentLoop.attemptCeiling - 1))
    }

    @Test("请求这条路上的挂钩出错不算请求出错:不问重试,原因写「挂钩出错:某某」")
    func requestChainHookFailure() async throws {
        let troublemakers: [(String, (LoopEvents) -> Void)] = [
            ("请求发出前的挂钩", { events in events.on("挑刺的") { (_: RequestWillSend) -> RequestControls in throw Bang() } }),
            ("文字增量的接的人", { events in events.on("挑刺的") { (_: TextDelta) -> Void in throw Bang() } }),
            ("请求配置入账的接的人", { events in events.on("挑刺的") { (_: RequestAppended) -> Void in throw Bang() } }),
        ]
        for (scene, register) in troublemakers {
            let events = LoopEvents()
            let trail = EventTrail().register(on: events)
            events.on("重试") { (_: RequestDidFail) -> RetryDecision in
                Issue.record("挂钩出错不该问重试(\(scene))")
                return .giveUp
            }
            register(events)
            do {
                _ = try await loop(ScriptedLoopModel([.say("好", deltas: ["好"])]), events: events).run(start)
                Issue.record("应当出错(\(scene))")
            } catch let aborted as LoopAborted {
                #expect(aborted.reason == "挂钩出错:挑刺的", Comment(rawValue: scene))
            }
            #expect(!trail.all.contains("requestDidFail"), Comment(rawValue: scene))
        }
    }

    @Test("改写按项合:甲改结果文字、乙只补图,两样都留;控制项甲限输出、乙只关思考,两样都留")
    func rewritesMergeFieldwise() async throws {
        let events = LoopEvents()
        events.on("甲") { (_: ResultWillRecord) -> ResultEdit in ResultEdit(detail: "甲改的") }
        events.on("乙") { (event: ResultWillRecord) -> ResultEdit in
            event.result.detail == "甲改的" ? ResultEdit(image: Data([1])) : .noOpinion
        }
        events.on("限输出") { (_: RequestWillSend) -> RequestControls in RequestControls(maxOutputTokens: 4096) }
        events.on("关思考") { (_: RequestWillSend) -> RequestControls in RequestControls(thinking: false) }
        let model = ScriptedLoopModel([.call("c1", "look"), .say("好")])
        let outcome = try await loop(model, events: events).run(start)
        let edited = results(outcome.conversation).first?.result
        #expect(edited?.detail == "甲改的")
        #expect(edited?.image == Data([1]))
        #expect(edited?.ok == true)
        let controls = RequestControls(maxOutputTokens: 4096, thinking: false)
        #expect(model.requests.map(\.controls) == [controls, controls])
    }

    @Test("步号各有各的:收尾那一步恒为上限加一(不接着数);步数用尽后的最后一问挂在最后一步上(last)")
    func closingAndWrapUpStepNumbers() async throws {
        func boundaries(maxSteps: Int, beats: [ScriptedBeat], again: @escaping @Sendable (TurnEndReason) -> Bool) async throws -> [String] {
            let events = LoopEvents()
            let numbers = Trail()
            events.on("记步号") { (event: StepBoundary) -> StepDecision in
                numbers.note("\(event.step)\(event.last ? " 末" : "")")
                return .noOpinion
            }
            events.on("收尾一问") { (event: TurnWillEnd) -> TurnEndDecision in
                again(event.reason) ? .onceMore(tail: TailAddition(perStep: ["请写进展"])) : .noOpinion
            }
            _ = try await loop(ScriptedLoopModel(beats), events: events, maxSteps: maxSteps).run(start)
            return numbers.all
        }
        // 第 1 步做完就收尾:收尾那一步不是第 2 步,是上限加一
        #expect(try await boundaries(maxSteps: 5, beats: [.say("好"), .say("进展")], again: { $0 == .modelDone }) == ["1", "6"])
        // 步数用尽:最后一问挂在最后一步上,收尾那一步还是上限加一
        #expect(try await boundaries(maxSteps: 2, beats: [.call("c1", "look"), .call("c2", "look"), .say("进展")],
                                     again: { $0 == .stepLimit }) == ["1", "2", "2 末", "3"])
    }

    @Test("压缩之前说不压:这一步不压;上下文超长的强制压缩不问、照压")
    func compactionSkip() async throws {
        let events = LoopEvents()
        events.on("先不压") { (_: CompactionWillRun) -> CompactionDecision in .skipCompaction }
        let compactor = ScriptedCompactor(slimOnOverflow: true)
        let model = ScriptedLoopModel([.overflow, .say("好")])
        let outcome = try await loop(model, events: events, tools: [], sensors: ScriptedScreen(), compactor: compactor).run(start)
        #expect(outcome.finalText == "好")
        #expect(compactor.log.map { String($0.split(separator: "\t")[1]) } == ["context-overflow"])
    }

    // MARK: - 回复与调用

    @Test("回复入账前只能减:丢调用、删字;丢掉的调用不执行、也不用配对")
    func replyShrinks() async throws {
        let events = LoopEvents()
        events.on("精简") { (event: ReplyWillRecord) -> ReplyEdit in
            guard event.reply.calls.count == 2 else { return .noOpinion }
            return ReplyEdit(AssistantMessage(text: String(event.reply.text.dropLast()), calls: [event.reply.calls[0]]))
        }
        let model = ScriptedLoopModel([.calls([("a", "look"), ("b", "look")], text: "做两件"), .say("好")])
        let outcome = try await loop(model, events: events, maxCallsPerTurn: 2).run(start)
        let replies = outcome.conversation.items.compactMap { if case .assistant(let message) = $0 { message } else { nil } }
        #expect(replies.first == AssistantMessage(text: "做两", calls: [ToolCall(id: "a", name: "look", args: [:])]))
        #expect(results(outcome.conversation).map(\.id) == ["a"])
    }

    @Test("回复加了字:循环校验不过,按挂钩出错收尾,原因写明是哪个挂钩")
    func replyAdditionRejected() async throws {
        let events = LoopEvents()
        let trail = EventTrail().register(on: events)
        events.on("多事的") { (event: ReplyWillRecord) -> ReplyEdit in ReplyEdit(AssistantMessage(text: event.reply.text + "多")) }
        let model = ScriptedLoopModel([.say("好")])
        do {
            _ = try await loop(model, events: events).run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "挂钩出错:多事的")
        }
        #expect(trail.all.last == "runDidEnd")
    }

    @Test("调用编排说不执行:那个调用不执行,回喂编排给的结果;其余照常")
    func planSkipsCall() async throws {
        let events = LoopEvents()
        let skipped = ToolResult(effect: .refused, detail: "编排拦下")
        events.on("编排") { (event: PlanCalls) -> CallPlan in CallPlan(of: event.calls.count, verdicts: [1: .skip(skipped)]) }
        let model = ScriptedLoopModel([.calls([("a", "look"), ("b", "look")]), .say("好")])
        let outcome = try await loop(model, events: events, maxCallsPerTurn: 2).run(start)
        #expect(results(outcome.conversation).map(\.result) == [.success("look 完成"), skipped])
    }

    @Test("工具结果入账前只改得了回喂的文字:成败与效果等级不改;后面的看到的是前一个改过的,执行完带的是改过的")
    func resultEdit() async throws {
        let events = LoopEvents()
        let seen = Trail()
        let finished = Trail()
        events.on("甲") { (event: ResultWillRecord) -> ResultEdit in
            seen.note(event.result.detail)
            return ResultEdit(detail: "换个说法")
        }
        events.on("乙") { (event: ResultWillRecord) -> ResultEdit in
            seen.note(event.result.detail)
            return .noOpinion
        }
        events.on("看执行完") { (event: ToolFinished) in finished.note(event.result.detail) }
        let tools = ScriptedTools(specs: Self.screenTools, behavior: ["look": .failed("没干成")])
        let model = ScriptedLoopModel([.call("c1", "look"), .say("好")])
        let outcome = try await AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", events: events).run(start)
        #expect(seen.all == ["没干成", "换个说法"])
        #expect(finished.all == ["换个说法"])
        #expect(results(outcome.conversation).map(\.result) == [ToolResult(ok: false, detail: "换个说法")])
    }

    @Test("取观察之后能替换:入账的、发给模型的都是替换后的")
    func observationRewritten() async throws {
        let events = LoopEvents()
        events.on("换图") { (_: ObservationWillRecord) -> ObservationEdit in ObservationEdit(Observation(text: "换过的")) }
        let model = ScriptedLoopModel([.say("好")])
        let outcome = try await loop(model, events: events, sensors: ScriptedScreen()).run(start)
        let observations = outcome.conversation.items.compactMap { if case .observation(let observation) = $0 { observation } else { nil } }
        #expect(observations.map(\.text) == ["换过的"])
        #expect(model.requests[0].items.last == .observation(Observation(text: "换过的")))
    }

    // MARK: - 出错与收尾

    @Test("挂钩出错:这一轮照出错收尾,原因写明是哪个挂钩;调用照样配对——动作已经做了的如实写「已执行」")
    func hookFailurePairsLedger() async throws {
        let events = LoopEvents()
        let trail = EventTrail().register(on: events)
        let ended = Box<RunDidEnd>()
        events.on("看收场") { [ended] (event: RunDidEnd) in ended.value = event }
        events.on("出事的") { (_: ResultWillRecord) -> ResultEdit in throw Bang() }
        let model = ScriptedLoopModel([.calls([("a", "look"), ("b", "look")])])
        do {
            _ = try await loop(model, events: events, maxCallsPerTurn: 2).run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "挂钩出错:出事的")
            #expect(aborted.underlying is Bang)
            // 第一个调用的动作做了(执行器已经返回),只是结果没入账
            #expect(results(aborted.conversation).map(\.result.detail)
                == ["已执行,结果没入账:挂钩出错:出事的", "未执行:前一个动作出错"])
        }
        #expect(ended.value?.outcome == nil)
        #expect(ended.value?.failure?.reason == "挂钩出错:出事的")
        #expect(trail.all.last == "runDidEnd")
    }

    @Test("接播报的人出错:同样按挂钩出错收尾")
    func broadcastReceiverFailure() async throws {
        let events = LoopEvents()
        events.on("挑刺的") { (event: Appended) in
            if case .assistant? = event.entry.item { throw Bang() }
        }
        do {
            _ = try await loop(ScriptedLoopModel([.say("好")]), events: events).run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "挂钩出错:挑刺的")
        }
    }

    @Test("停止时挂钩等的东西被打断:照旧按打断收尾,不算挂钩出错;没执行的调用照样配对")
    func cancelledHookIsInterruption() async throws {
        let events = LoopEvents()
        events.on("等东西的") { (_: CallWillExecute) -> CallBlock in throw CancellationError() }
        do {
            _ = try await loop(ScriptedLoopModel([.calls([("c1", "look"), ("c2", "look")])]), events: events,
                               maxCallsPerTurn: 2).run(start)
            Issue.record("应当被打断")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "打断")
            #expect(aborted.underlying is CancellationError)
            #expect(results(aborted.conversation).map(\.result.detail) == ["已取消:会话被打断", "已取消:会话被打断"])
        }
    }

    @Test("调用编排的挂钩出错:回复已经入账,它的调用各补一条「未执行」,原因写明是哪个挂钩")
    func planHookFailurePairsCalls() async throws {
        let events = LoopEvents()
        events.on("编排") { (_: PlanCalls) -> CallPlan in throw Bang() }
        do {
            _ = try await loop(ScriptedLoopModel([.calls([("c1", "look"), ("c2", "look")])]), events: events,
                               maxCallsPerTurn: 2).run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "挂钩出错:编排")
            #expect(results(aborted.conversation).map(\.result.detail) == ["未执行:挂钩出错:编排", "未执行:挂钩出错:编排"])
        }
    }

    @Test("结果入了账、接「入账」播报的人出错:这个调用不再补第二条结果,同批余下的照补")
    func receiverFailureAfterResultDoesNotDoublePair() async throws {
        let events = LoopEvents()
        events.on("挑刺的") { (event: Appended) in
            if case .toolResult("c1", _, _)? = event.entry.item { throw Bang() }
        }
        do {
            _ = try await loop(ScriptedLoopModel([.calls([("c1", "look"), ("c2", "look")])]), events: events,
                               maxCallsPerTurn: 2).run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == "挂钩出错:挑刺的")
            let paired = results(aborted.conversation)
            #expect(paired.map(\.id) == ["c1", "c2"])
            #expect(paired[0].result.ok)
            #expect(paired[1].result.detail == "未执行:前一个动作出错")
        }
    }

    @Test("一轮收尾说再发一次:多发一步,不带工具、不读插队格,尾部加那段指令;结局不变,一轮只答应一次")
    func wrapUpOnce() async throws {
        let inbox = AgentInbox()
        let summary = "已完成:一件;进行到:一半;还剩:一半;卡在哪:没有"
        let model = ScriptedLoopModel([.call("c1", "look", text: "再来"), .call("c2", "look", text: "再来"), .say(summary)])
        model.onStep = { step in if step == 2 { inbox.steer(InboxMessage(id: "s", text: "插一句")) } }
        let events = LoopEvents().tail(ScriptedTail(["状态"]))
        let trail = EventTrail().register(on: events)
        let asked = Trail()
        events.on("收尾一问") { (event: TurnWillEnd) -> TurnEndDecision in
            asked.note(event.reason == .stepLimit ? "到墙" : "别的")
            return event.reason == .stepLimit ? .onceMore(tail: TailAddition(perStep: ["请按四段写明进展"])) : .noOpinion
        }
        let outcome = try await loop(model, events: events, maxSteps: 2, inbox: inbox).run(start)
        #expect(asked.all == ["到墙"])
        #expect(model.requests.count == 3)
        #expect(model.requests[2].tools.isEmpty)
        #expect(model.requests[2].runtimeContext == "状态\n请按四段写明进展")
        #expect(outcome.hitStepLimit && !outcome.stuck)
        #expect(outcome.finalText == summary)
        #expect(!users(outcome.conversation).contains("插一句"))
        #expect(inbox.hasSteer)
        // 收尾那次请求不带工具:请求配置变了,照「变了就重记」多记一条
        #expect(trail.all.suffix(10) == [
            "turnWillEnd", "stepBoundary", "compactionWillRun", "thinking", "requestWillSend", "requestAppended",
            "replyWillRecord", "appended", "turnDidEnd", "runDidEnd",
        ])
        #expect(try requests(outcome.conversation) == model.requests)
    }

    @Test("收尾请求自己出错:退回原来的结局")
    func wrapUpFailureKeepsOutcome() async throws {
        let events = LoopEvents()
        events.on("收尾一问") { (event: TurnWillEnd) -> TurnEndDecision in
            event.reason == .stepLimit ? .onceMore(tail: TailAddition(perStep: ["请按四段写明进展"])) : .noOpinion
        }
        let model = ScriptedLoopModel([.call("c1", "look", text: "再来"), .call("c2", "look", text: "再来"), .modelFails])
        let outcome = try await loop(model, events: events, maxSteps: 2).run(start)
        #expect(outcome.hitStepLimit)
        #expect(outcome.finalText == "再来")
        #expect(model.requests.count == 3)
    }

    @Test("做完、收场两个通知带着最终结局;它们与「运行开始」不返回结论")
    func endingsCarryOutcome() async throws {
        let events = LoopEvents()
        let seen = Trail()
        events.on("看结局") { (event: TurnDidEnd) in seen.note("一轮:\(event.outcome.finalText)") }
        events.on("看结局") { (event: RunDidEnd) in
            seen.note("运行:\(event.outcome?.finalText ?? "-") 出错了:\(event.failure != nil)")
        }
        _ = try await loop(ScriptedLoopModel([.say("好")]), events: events).run(start)
        #expect(seen.all == ["一轮:好", "运行:好 出错了:false"])
    }
}
