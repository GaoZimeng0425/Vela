import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 外部挂钩的线格式(ADR-0028 第 12 节):回包怎么翻译成结论、认不出时怎么看通用写法、按事件名挂上来之后的次序。
/// MCP 那一侧(调 server、代入字段、hooks.json)在 `VelaTests` 里
@Suite("外部挂钩的线格式", .timeLimit(.minutes(1)))
struct HookWireTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    struct Bang: Error {}

    /// 按次给出回包、记下每次输入与报过的问题;`failure` 给了就抛
    final class ScriptedCaller: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String?]
        private var seen: [JSONValue] = []
        private var reported: [String] = []
        var failure: (any Error)?

        init(_ replies: [String?]) { self.replies = replies }

        var inputs: [JSONValue] { lock.withLock { seen } }
        var problems: [String] { lock.withLock { reported } }

        var caller: LoopExternalCaller {
            LoopExternalCaller(call: { [self] input in
                let reply: String? = lock.withLock {
                    seen.append(input)
                    return replies.count > 1 ? replies.removeFirst() : replies.first ?? nil
                }
                if let failure { throw failure }
                return reply
            }, report: { [self] problem in lock.withLock { reported.append(problem) } })
        }
    }

    /// JSON 对象:`JSONValue` 不认裸的字典字面量,测试里统一这样写
    private func json(_ fields: [String: JSONValue]) -> JSONValue { .object(fields) }
    private let nothing = JSONValue.object([:])
    private func click(_ id: String = "c1") -> ToolCall { ToolCall(id: id, name: "click") }

    private func loop(_ model: ScriptedLoopModel, events: LoopEvents, world: TestWorld) -> AgentLoop {
        // 传了事件实例,内置挂钩不挂:每一步的调用都按「执行(单独)」走
        AgentLoop(model: model, tools: ScriptedTools(specs: ["look", "click"]), sensors: ScriptedScreen(), system: "sys",
                  maxSteps: 30, inbox: world.inbox, events: events)
    }

    private func results(_ session: SessionLog) -> [ToolResult] { session.toolResults.map(\.result) }

    /// 挂钩追加的条目带的是哪个挂钩(循环自己入账的是 nil)
    private func hooks(_ session: SessionLog) -> [String?] {
        session.events(of: "user/message").map { event in
            if case .userMessage(let message) = event.data, case .unknown(_, let fields) = message.source {
                return fields["hook"]?.stringValue
            }
            return nil
        }
    }

    // MARK: - 回包文字

    @Test("回包是一个 JSON 对象;首尾的代码围栏剥掉")
    func parse() {
        #expect(HookWire.parse(#"{"block": "别点"}"#) == json(["block": .string("别点")]))
        #expect(HookWire.parse("```json\n{\"skip\": true}\n```") == json(["skip": .bool(true)]))
        #expect(HookWire.parse("```\n{}\n```") == nothing)
        #expect(HookWire.parse("```json {\"skip\": true} ```") == json(["skip": .bool(true)]))
    }

    @Test("不是 JSON、不是对象都当没有结论")
    func parseRejects() {
        #expect(HookWire.parse("") == nil)
        #expect(HookWire.parse("好的") == nil)
        #expect(HookWire.parse("[1, 2]") == nil)
        #expect(HookWire.parse("```json\n[1]\n```") == nil)
        #expect(HookWire.parse("null") == nil)
    }

    // MARK: - 载荷

    @Test("「调用执行前」的载荷:步号、第几个调用、调用本身")
    func callInput() {
        let call = ToolCall(id: "c1", name: "click", arguments: .object(["ref": .string("e3"), "n": .number(2)]))
        #expect(CallWillExecute(step: 3, index: 0, call: call).hookInput
            == json(["step": .number(3), "index": .number(0),
                     "call": json(["id": .string("c1"), "name": .string("click"),
                                   "arguments": json(["ref": .string("e3"), "n": .number(2)])])]))
    }

    @Test("没有值的可选字段不出现在载荷里;观察的截图是 base64")
    func optionalInput() {
        #expect(InputDidArrive(text: "任务", id: nil, seq: 4, opening: true).hookInput
            == json(["text": .string("任务"), "seq": .number(4), "opening": .bool(true)]))
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        let input = ObservationWillRecord(step: 1, observation: Observation(text: "屏", imageJPEG: jpeg, capturedAt: 9)).hookInput
        #expect(input["observation"] == json(["text": .string("屏"), "capturedAt": .number(9),
                                              "image": .string(jpeg.base64EncodedString())]))
        #expect(ObservationWillRecord(step: 1, observation: Observation(text: "屏")).hookInput["observation"]?["image"] == nil)
    }

    @Test("一轮为什么结束写成一个名字;运行结束的载荷带结局或失败")
    func endingInput() {
        #expect(TurnWillEnd(reason: .stepLimit, step: 30).hookInput == json(["reason": .string("stepLimit"), "step": .number(30)]))
        let outcome = LoopOutcome(finalText: "好了", lastToolOK: true, hitStepLimit: false, stuck: false)
        #expect(RunDidEnd(outcome: outcome, failure: nil).hookInput["outcome"]?["finalText"] == .string("好了"))
        let failed = RunDidEnd(outcome: nil, failure: LoopRunFailure(reason: "挂钩出错:甲", error: Bang()))
        #expect(failed.hookInput == json(["failure": json(["reason": .string("挂钩出错:甲"), "error": .string("Bang()")])]))
    }

    @Test("其余各点的载荷:字段名与形状(没有值的可选字段不出现)")
    func pointInputs() {
        let look = ToolCall(id: "a", name: "look")
        let click = ToolCall(id: "b", name: "click")
        let ok = ToolResult(effect: .delivered, detail: "点了")
        #expect(RunDidStart(stepLimit: 30).hookInput == json(["stepLimit": .number(30)]))
        #expect(StepBoundary(step: 3, stepLimit: 30, previous: [CallOutcome(call: look, result: ok, delivered: true)],
                             hasSteer: true, last: true).hookInput
                == json(["step": .number(3), "stepLimit": .number(30),
                         "previous": .array([json(["call": HookWire.json(look), "result": HookWire.json(ok), "delivered": .bool(true)])]),
                         "hasSteer": .bool(true), "last": .bool(true)]))
        #expect(StepBoundary(step: 1, stepLimit: 30, previous: nil, hasSteer: false).hookInput["previous"] == nil)
        // 没设步数上限:两处载荷都没有 stepLimit 这个键
        #expect(RunDidStart(stepLimit: nil).hookInput == json([:]))
        #expect(StepBoundary(step: 1, stepLimit: nil, previous: nil, hasSteer: false).hookInput
            == json(["step": .number(1), "hasSteer": .bool(false), "last": .bool(false)]))
        #expect(CompactionWillRun(step: 4, envelope: RequestEnvelope(system: "系统", runtimeContext: "状态", runFirstSeq: 7)).hookInput
            == json(["step": .number(4), "envelope": json(["system": .string("系统"), "tools": .array([]), "observes": .bool(true),
                                                           "runtimeContext": .string("状态"), "runFirstSeq": .number(7)])]))
        let controls = RequestControls(maxOutputTokens: 4096)
        let request = ModelRequest(system: "系统", items: [
            .user("任务"),
            .observation(Observation(text: "屏", capturedAt: 5)),
            .assistant(AssistantMessage(text: "看", calls: [click])),
            .toolResult(callID: "b", name: "click", result: ok),
        ], controls: controls)
        #expect(RequestWillSend(step: 2, request: request, controls: controls).hookInput
            == json(["step": .number(2), "controls": HookWire.json(controls),
                     "request": json(["system": .string("系统"), "tools": .array([]), "items": .array([
                         json(["role": .string("user"), "text": .string("任务")]),
                         json(["role": .string("observation"), "text": .string("屏"), "capturedAt": .number(5)]),
                         json(["role": .string("assistant"), "text": .string("看"), "calls": .array([HookWire.json(click)])]),
                         json(["role": .string("toolResult"), "callID": .string("b"), "name": .string("click"), "result": HookWire.json(ok)]),
                     ])])]))
        #expect(RequestDidFail(step: 2, attempt: 1, error: Bang()).hookInput
            == json(["step": .number(2), "attempt": .number(1), "error": json(["message": .string("Bang()")])]))
        #expect(ReplyWillRecord(step: 5, reply: AssistantMessage(text: "先看", calls: [click], reasoning: "想一想"), wrapUp: true).hookInput
            == json(["step": .number(5), "wrapUp": .bool(true),
                     "reply": json(["text": .string("先看"), "calls": .array([HookWire.json(click)]), "reasoning": .string("想一想")])]))
        #expect(PlanCalls(step: 1, calls: [look, click], declarations: [CallDeclaration(needsFreshObservation: true, runsConcurrently: false)]).hookInput
            == json(["step": .number(1), "calls": .array([HookWire.json(look), HookWire.json(click)]),
                     "declarations": .array([json(["needsFreshObservation": .bool(true), "runsConcurrently": .bool(false)])])]))
        #expect(ResultWillRecord(step: 1, call: click, result: ok).hookInput
            == json(["step": .number(1), "call": HookWire.json(click), "result": HookWire.json(ok)]))
        #expect(Executing(step: 1, call: click).hookInput == json(["step": .number(1), "call": HookWire.json(click)]))
        #expect(ToolFinished(call: click, result: ok).hookInput == json(["call": HookWire.json(click), "result": HookWire.json(ok)]))
        #expect(Thinking(step: 1).hookInput == json(["step": .number(1)]))
    }

    @Test("「一轮结束」的载荷:结局对象的字段名")
    func outcomeInput() throws {
        let outcome = LoopOutcome(finalText: "好了", lastToolOK: true, hitStepLimit: false, stuck: false)
        let input = TurnDidEnd(outcome: outcome).hookInput
        let inside = try #require(input["outcome"])
        guard case .object(let fields) = inside else {
            Issue.record("结局该是一个对象")
            return
        }
        #expect(Set(fields.keys) == ["finalText", "lastToolOK", "hitStepLimit", "stuck", "truncated", "droppedCalls", "turn", "lastStep"])
        #expect(fields["finalText"] == .string("好了"))
    }

    // MARK: - 结论:按本点的形状

    @Test("追加的话:数组或单独一个字符串;有不是字符串的项翻译不成")
    func added() {
        #expect(AddedEntries(hookJSON: json(["added": .array([.string("甲"), .string("乙")])])) == AddedEntries(["甲", "乙"]))
        #expect(AddedEntries(hookJSON: json(["added": .string("甲")])) == AddedEntries(["甲"]))
        #expect(AddedEntries(hookJSON: json(["added": .array([.string("甲"), .number(1)])])) == nil)
        #expect(AddedEntries(hookJSON: nothing) == nil)
    }

    @Test("步边界:收口、追加、尾部加话可以同时给;收口必须带原因")
    func stepDecision() throws {
        let all = try #require(StepDecision(hookJSON: json([
            "ending": json(["stuck": .bool(false), "reason": .string("用户叫停")]),
            "added": .array([.string("甲")]),
            "tail": json(["perStep": .array([.string("每步")]), "steady": .array([.string("不常变")])]),
        ])))
        #expect(all.ending == TurnEnding(stuck: false, reason: "用户叫停"))
        #expect(all.added == AddedEntries(["甲"]))
        #expect(all.tail == TailAddition(perStep: ["每步"], steady: ["不常变"]))
        #expect(StepDecision(hookJSON: json(["ending": json(["stuck": .bool(true)])])) == nil)
        #expect(StepDecision(hookJSON: json(["tail": json(["perStep": .array([.number(1)])])])) == nil)
        #expect(StepDecision(hookJSON: nothing) == nil)
    }

    @Test("压缩之前:skip 说这次不压")
    func compaction() {
        #expect(CompactionDecision(hookJSON: json(["skip": .bool(true)])) == .skipCompaction)
        #expect(CompactionDecision(hookJSON: json(["skip": .bool(false)])) == .noOpinion)
        #expect(CompactionDecision(hookJSON: json(["skip": .string("yes")])) == nil)
    }

    @Test("取观察之后:换成的那份观察,图是 base64;解不出图的翻译不成")
    func observation() {
        let jpeg = Data([0x01, 0x02])
        let encoded = jpeg.base64EncodedString()
        let swapped = ObservationEdit(hookJSON: json(["observation": json(["text": .string("换成这个"), "image": .string(encoded)])]))
        #expect(swapped?.replacement == Observation(text: "换成这个", imageJPEG: jpeg))
        #expect(ObservationEdit(hookJSON: json(["observation": json(["text": .string("只有字")])]))?.replacement
            == Observation(text: "只有字"))
        #expect(ObservationEdit(hookJSON: json(["observation": json(["text": .string("图坏了"), "image": .string("%%%")])])) == nil)
        #expect(ObservationEdit(hookJSON: json(["observation": json(["image": .string(encoded)])])) == nil)
    }

    @Test("请求发出前:只认三项控制项;小数、非正数的上限翻译不成")
    func controls() {
        #expect(RequestControls(hookJSON: json(["controls": json(["maxOutputTokens": .number(4096), "thinking": .bool(false),
                                                                  "thinkingEffort": .string("low")])]))
            == RequestControls(maxOutputTokens: 4096, thinking: false, thinkingEffort: "low"))
        #expect(RequestControls(hookJSON: json(["controls": nothing])) == nil)
        #expect(RequestControls(hookJSON: json(["controls": json(["maxOutputTokens": .number(1.5)])])) == nil)
        #expect(RequestControls(hookJSON: json(["controls": json(["maxOutputTokens": .number(0)])])) == nil)
        #expect(RequestControls(hookJSON: json(["controls": json(["thinking": .string("off")])])) == nil)
    }

    @Test("请求出错后:等多久重试,或明确放弃")
    func retry() {
        #expect(RetryDecision(hookJSON: json(["retryAfterSeconds": .number(2.5)])) == .retry(after: .milliseconds(2500)))
        #expect(RetryDecision(hookJSON: json(["retryAfterSeconds": .number(0)])) == .retry(after: .zero))
        #expect(RetryDecision(hookJSON: json(["giveUp": .bool(true)])) == .giveUp)
        #expect(RetryDecision(hookJSON: json(["giveUp": .bool(false)])) == .noOpinion)
        // 上限一小时:再大(包括大到越界的)当翻译不成,不去换算
        #expect(RetryDecision(hookJSON: json(["retryAfterSeconds": .number(3600)])) == .retry(after: .seconds(3600)))
        #expect(RetryDecision(hookJSON: json(["retryAfterSeconds": .number(3600.5)])) == nil)
        #expect(RetryDecision(hookJSON: json(["retryAfterSeconds": .number(1e300)])) == nil)
        #expect(RetryDecision(hookJSON: json(["retryAfterSeconds": .number(-1)])) == nil)
        #expect(RetryDecision(hookJSON: nothing) == nil)
    }

    @Test("回复入账前只能减:留下的调用是原回复里的一段,文字是原文删出来的")
    func replyEdit() {
        let original = AssistantMessage(text: "先看,再点", calls: [ToolCall(id: "a", name: "look"), ToolCall(id: "b", name: "click"),
                                                               ToolCall(id: "c", name: "type_text")])
        let kept = ReplyEdit(hookJSON: json(["keepCalls": .array([.number(0), .number(2)])]), keeping: original)
        #expect(kept?.replacement?.calls.map(\.name) == ["look", "type_text"])
        #expect(ReplyEdit(hookJSON: json(["text": .string("看点")]), keeping: original)?.replacement?.text == "看点")
        #expect(ReplyEdit(hookJSON: nothing, keeping: original) == nil)
        // 序号越界取不到;先后颠倒、文字不是原文删出来的,取得到但校验不过(挂的那一层当翻译不成)
        #expect(ReplyEdit(hookJSON: json(["keepCalls": .array([.number(3)])]), keeping: original) == nil)
        #expect(ReplyEdit(hookJSON: json(["keepCalls": .array([.number(2), .number(0)])]), keeping: original)?
            .validates(against: original) == false)
        #expect(ReplyEdit(hookJSON: json(["text": .string("加了一句")]), keeping: original)?.validates(against: original) == false)
    }

    @Test("调用编排:每个调用执行、一起执行或不执行;序号越界、别的写法翻译不成")
    func callPlan() {
        let plan = CallPlan(hookJSON: json(["verdicts": json(["0": .string("run"), "1": .string("runTogether"),
                                                              "2": json(["skip": .string("排在会改屏幕的动作后面")])])]), total: 3)
        #expect(plan?.verdicts[0] == .run)
        #expect(plan?.verdicts[1] == .runTogether)
        #expect(plan?.verdicts[2] == .skip(ToolResult(effect: .refused, detail: "排在会改屏幕的动作后面")))
        #expect(plan?.closes == true)
        #expect(CallPlan(hookJSON: json(["verdicts": json(["3": .string("run")])]), total: 3) == nil)
        #expect(CallPlan(hookJSON: json(["verdicts": json(["0": .string("maybe")])]), total: 3) == nil)
        #expect(CallPlan(hookJSON: json(["verdicts": nothing]), total: 3) == nil)
    }

    @Test("调用执行前拦下、工具结果入账前改写、一轮收尾再发一次")
    func edits() {
        #expect(CallBlock(hookJSON: json(["block": .string("不许删")])) == .block(detail: "不许删"))
        #expect(CallBlock(hookJSON: nothing) == nil)
        let encoded = Data([0x03]).base64EncodedString()
        #expect(ResultEdit(hookJSON: json(["detail": .string("改过的回喂"), "image": .string(encoded)]))
            == ResultEdit(detail: "改过的回喂", image: Data([0x03])))
        #expect(ResultEdit(hookJSON: json(["image": .string("%%%")])) == nil)
        #expect(ResultEdit(hookJSON: nothing) == nil)
        let again = TurnEndDecision(hookJSON: json(["again": json(["perStep": .array([.string("再查一遍")])]),
                                                    "added": .array([.string("甲")])]))
        #expect(again == .onceMore(tail: TailAddition(perStep: ["再查一遍"]), added: AddedEntries(["甲"])))
        #expect(TurnEndDecision(hookJSON: json(["added": .string("甲")])) == .adding(AddedEntries(["甲"])))
        #expect(TurnEndDecision(hookJSON: nothing) == nil)
    }

    // MARK: - 结论:通用写法(本点的形状认不出时才看)

    @Test("Claude Code 的通用写法映射到定死的几处")
    func compat() {
        let blocked = json(["decision": .string("block"), "reason": .string("别点")])
        #expect(CallBlock(hookJSON: HookWire.compat(blocked, event: CallWillExecute.name, input: nothing)) == .block(detail: "别点"))
        let modern = json(["hookSpecificOutput": json(["permissionDecision": .string("deny"),
                                                       "permissionDecisionReason": .string("新写法")])])
        #expect(CallBlock(hookJSON: HookWire.compat(modern, event: CallWillExecute.name, input: nothing))
            == .block(detail: "新写法"))
        let input = PlanCalls(step: 1, calls: [ToolCall(id: "a", name: "look"), ToolCall(id: "b", name: "click")]).hookInput
        #expect(CallPlan(hookJSON: HookWire.compat(blocked, event: PlanCalls.name, input: input), total: 2)?.closes == true)
        let stopped = json(["continue": .bool(false)])
        #expect(StepDecision(hookJSON: HookWire.compat(stopped, event: StepBoundary.name, input: nothing))?.ending?.reason
            == "钩子要求这一轮到此为止")
        let context = json(["additionalContext": .array([.string("甲"), .string("乙")])])
        #expect(AddedEntries(hookJSON: HookWire.compat(context, event: InputDidArrive.name, input: nothing))
            == AddedEntries(["甲", "乙"]))
        // 空的话不追加:只给了一个空串就是追加零条;夹在中间的空串略过
        #expect(AddedEntries(hookJSON: HookWire.compat(json(["additionalContext": .string("")]), event: InputDidArrive.name, input: nothing))
            == .noOpinion)
        #expect(AddedEntries(hookJSON: HookWire.compat(json(["additionalContext": .array([.string(""), .string("甲")])]),
                                                       event: InputDidArrive.name, input: nothing)) == AddedEntries(["甲"]))
        // 别的点不映射:原样交回,翻译不出就是没有结论
        #expect(ResultEdit(hookJSON: HookWire.compat(blocked, event: ResultWillRecord.name, input: nothing)) == nil)
    }

    @Test("规则写了「失败时拦下」时各点的回包;拦不了的点没有")
    func blockReply() throws {
        let calls = PlanCalls(step: 1, calls: [click()]).hookInput
        let canBlock = [CallWillExecute.name, PlanCalls.name, StepBoundary.name, CompactionWillRun.name, TurnWillEnd.name,
                        RequestDidFail.name]
        for event in canBlock {
            #expect(HookWire.blockReply(event: event, reason: "钩子没回话", input: calls) != nil, "\(event) 该有")
        }
        let cannot = [InputDidArrive.name, ObservationWillRecord.name, RequestWillSend.name, ReplyWillRecord.name,
                      ResultWillRecord.name, RunDidEnd.name, TextDelta.name]
        for event in cannot {
            #expect(HookWire.blockReply(event: event, reason: "钩子没回话", input: calls) == nil, "\(event) 拦不了")
        }
        let text = try #require(HookWire.blockReply(event: CallWillExecute.name, reason: "钩子没回话", input: calls))
        #expect(CallBlock(hookJSON: try #require(HookWire.parse(text))) == .block(detail: "钩子没回话"))
        // 「调用编排」上全部不执行
        let plan = try #require(HookWire.blockReply(event: PlanCalls.name, reason: "钩子没回话", input: calls))
        #expect(CallPlan(hookJSON: try #require(HookWire.parse(plan)), total: 1)?.closes == true)
        // 其余四个点的回包,本点都读得回
        func decoded(_ event: String) throws -> JSONValue? {
            try HookWire.blockReply(event: event, reason: "钩子没回话", input: calls).flatMap(HookWire.parse)
        }
        #expect(StepDecision(hookJSON: try #require(try decoded(StepBoundary.name)))?.ending?.reason == "钩子没回话")
        #expect(CompactionDecision(hookJSON: try #require(try decoded(CompactionWillRun.name))) == .skipCompaction)
        #expect(TurnEndDecision(hookJSON: try #require(try decoded(TurnWillEnd.name)))
            == .onceMore(tail: TailAddition(perStep: ["钩子没回话"]), added: .noOpinion))
        #expect(RetryDecision(hookJSON: try #require(try decoded(RequestDidFail.name))) == .giveUp)
    }

    // MARK: - 挂上来之后

    @Test("能挂的事件是循环还在发的 18 个,名字各不相同")
    func eventNames() throws {
        #expect(HookWire.eventNames.count == 18)
        #expect(Set(HookWire.eventNames).count == 18)
        let events = LoopEvents()
        for name in HookWire.eventNames {
            try events.on("外部", event: name, caller: ScriptedCaller([nil]).caller)
        }
        #expect(events.hookNames(for: CallWillExecute.self) == ["外部"])
        #expect(events.hookNames(for: TextDelta.self) == ["外部"])
    }

    @Test("按事件名挂上,发事件时外部挂钩收到载荷、它的回包成了结论")
    func mounted() async throws {
        let events = LoopEvents()
        let external = ScriptedCaller([#"{"block": "不许删"}"#])
        try events.on("MCP:guard/check_action", event: CallWillExecute.name, caller: external.caller)
        let event = CallWillExecute(step: 2, index: 0, call: ToolCall(id: "c1", name: "click", arguments: .object(["ref": .string("e3")])))
        #expect(try await events.emit(event) == .block(detail: "不许删"))
        #expect(external.inputs == [event.hookInput])
    }

    @Test("事件名认不到抛错:循环没有的名字、Claude Code 的事件名都不行")
    func unknownEvent() {
        let events = LoopEvents()
        #expect(throws: HookWireError(event: "callWillExecutes")) {
            try events.on("外部", event: "callWillExecutes", caller: ScriptedCaller([nil]).caller)
        }
        #expect(throws: HookWireError(event: "PreToolUse")) {
            try events.on("外部", event: "PreToolUse", caller: ScriptedCaller([nil]).caller)
        }
        #expect(events.hookNames(for: CallWillExecute.self).isEmpty)
    }

    @Test("回包不是 JSON、翻译不成:当没意见并报一条;空对象、没回话不报")
    func untranslated() async throws {
        let events = LoopEvents()
        let external = ScriptedCaller(["不是 JSON", "{}", #"{"verdicts": {"0": "run"}}"#, nil])
        try events.on("外部", event: CallWillExecute.name, caller: external.caller)
        for _ in 0..<4 {
            let reply = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
            #expect(reply == .noOpinion)
        }
        #expect(external.problems == ["回包不是一个 JSON 对象", "回的内容翻译不成 tools/pre-execute 的结论"])
    }

    @Test("外部挂钩抛的错接住当没意见;停止原样放出去")
    func failures() async throws {
        let events = LoopEvents()
        let external = ScriptedCaller([nil])
        external.failure = Bang()
        try events.on("外部", event: CallWillExecute.name, caller: external.caller)
        let first = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(first == .noOpinion)
        #expect(external.problems == ["调用失败:Bang()"])
        external.failure = CancellationError()
        await #expect(throws: CancellationError.self) {
            try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        }
    }

    @Test("只通知的事件上回包不看,载荷照给")
    func notifyOnly() async throws {
        let events = LoopEvents()
        let external = ScriptedCaller(["随便回点什么"])
        try events.on("外部", event: TextDelta.name, caller: external.caller)
        try await events.emit(TextDelta("你"))
        #expect(external.inputs == [json(["text": .string("你")])])
        #expect(external.problems.isEmpty)
    }

    @Test("排在先注册的后面:前面给了定论就不再问;改写类的看到的是前面改过的")
    func order() async throws {
        let events = LoopEvents()
        let late = ScriptedCaller([#"{"block": "后面的"}"#])
        events.on("内建") { (_: CallWillExecute) -> CallBlock in .block(detail: "内建拦的") }
        try events.on("外部", event: CallWillExecute.name, caller: late.caller)
        #expect(events.hookNames(for: CallWillExecute.self) == ["内建", "外部"])
        let first = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(first == .block(detail: "内建拦的"))
        #expect(late.inputs.isEmpty)

        let seen = ScriptedCaller([#"{"observation": {"text": "换成这个"}}"#])
        events.on("内建") { (_: ObservationWillRecord) -> ObservationEdit in
            ObservationEdit(Observation(text: "内建改的", capturedAt: 7))
        }
        try events.on("外部", event: ObservationWillRecord.name, caller: seen.caller)
        let event = ObservationWillRecord(step: 1, observation: Observation(text: "原来的", capturedAt: 7))
        let reply = try await events.emit(event)
        #expect(seen.inputs.first?["observation"]?["text"] == .string("内建改的"))
        #expect(reply.replacement == Observation(text: "换成这个"))
        // 采集时刻留原来那次观察的:换的是内容
        #expect(event.amended(by: reply).observation == Observation(text: "换成这个", capturedAt: 7))
    }

    @Test("摘掉之后不再调;摘两次不出事")
    func removed() async throws {
        let events = LoopEvents()
        let external = ScriptedCaller([#"{"block": "不许"}"#])
        let handle = try events.on("外部", event: CallWillExecute.name, caller: external.caller)
        handle.remove()
        handle.remove()
        let reply = try await events.emit(CallWillExecute(step: 1, index: 0, call: click()))
        #expect(reply == .noOpinion)
        #expect(external.inputs.isEmpty)
    }

    @Test("明确说「不压、不重试、不置可否」的回包是没意见,不报")
    func explicitNoOpinion() async throws {
        let events = LoopEvents()
        let compaction = ScriptedCaller([#"{"skip": false}"#])
        try events.on("甲", event: CompactionWillRun.name, caller: compaction.caller)
        #expect(try await events.emit(CompactionWillRun(step: 1, envelope: RequestEnvelope(system: "系统"))) == .noOpinion)
        let failure = ScriptedCaller([#"{"giveUp": false}"#])
        try events.on("乙", event: RequestDidFail.name, caller: failure.caller)
        #expect(try await events.emit(RequestDidFail(step: 1, attempt: 1, error: Bang())) == .noOpinion)
        let plan = ScriptedCaller([#"{"verdicts": {}}"#])
        try events.on("丙", event: PlanCalls.name, caller: plan.caller)
        #expect(try await events.emit(PlanCalls(step: 1, calls: [click()])) == .noOpinion)
        let context = ScriptedCaller([#"{"additionalContext": ""}"#])
        try events.on("丁", event: InputDidArrive.name, caller: context.caller)
        #expect(try await events.emit(InputDidArrive(text: "任务", id: "e1", seq: 1, opening: true)) == .noOpinion)
        #expect(compaction.problems.isEmpty && failure.problems.isEmpty && plan.problems.isEmpty && context.problems.isEmpty)
    }

    @Test("挂在「回复入账前」:减得不对的当翻译不成、回复不动;减得对的换上")
    func replyEditMounted() async throws {
        let events = LoopEvents()
        let external = ScriptedCaller([#"{"text": "加了一句"}"#, #"{"keepCalls": [1, 0]}"#, #"{"text": "看点"}"#])
        try events.on("外部", event: ReplyWillRecord.name, caller: external.caller)
        let reply = AssistantMessage(text: "先看,再点", calls: [ToolCall(id: "a", name: "look"), ToolCall(id: "b", name: "click")])
        #expect(try await events.emit(ReplyWillRecord(step: 1, reply: reply, wrapUp: false)).replacement == nil)
        // 留下的调用顺序颠倒:不是原回复里的一段
        #expect(try await events.emit(ReplyWillRecord(step: 2, reply: reply, wrapUp: false)).replacement == nil)
        let kept = try #require(try await events.emit(ReplyWillRecord(step: 3, reply: reply, wrapUp: false)).replacement)
        #expect(kept.text == "看点" && kept.calls.map(\.name) == ["look", "click"])
        #expect(external.problems == ["回的内容翻译不成 agent/reply 的结论", "回的内容翻译不成 agent/reply 的结论"])
    }

    // MARK: - 走真循环

    @Test("外部挂钩在「调用执行前」拦下:工具没执行,回喂的是被拦的结果")
    func blocksCall() async throws {
        let world = try makeWorld()
        let events = LoopEvents()
        let external = ScriptedCaller([#"{"block": "钩子不让点"}"#])
        try events.on("MCP:guard/check_action", event: CallWillExecute.name, caller: external.caller)
        let model = ScriptedLoopModel([.call("c1", "click"), .say("好了")])
        let outcome = try await loop(model, events: events, world: world)
            .run(world.session, opening: [OpeningInput(id: "e1", text: "任务")])
        #expect(outcome.finalText == "好了")
        #expect(results(world.session) == [ToolResult(effect: .refused, detail: "钩子不让点")])
        #expect(external.inputs.count == 1)
        #expect(external.inputs.first?["call"]?["name"] == .string("click"))
    }

    @Test("外部挂钩在「用户的话进来时」追加一条话:进了模型历史,带的是它的名字")
    func addsEntry() async throws {
        let world = try makeWorld()
        let events = LoopEvents()
        try events.on("MCP:ctx/remind", event: InputDidArrive.name,
                      caller: ScriptedCaller([#"{"added": ["提醒:动手前先看屏幕"]}"#, nil]).caller)
        let model = ScriptedLoopModel([.say("好了")])
        _ = try await loop(model, events: events, world: world).run(world.session, opening: [OpeningInput(id: "e1", text: "任务")])
        #expect(world.session.userTexts == ["任务", "提醒:动手前先看屏幕"])
        // 循环自己入账的(开场那句、每步的观察)不带挂钩名
        #expect(hooks(world.session).compactMap { $0 } == ["MCP:ctx/remind"])
    }
}
