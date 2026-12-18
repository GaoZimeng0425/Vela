import Foundation
import Testing
@testable import AgentCore

/// 事件实例怎么合(ADR-0028 第 4 节「多个挂钩怎么合」「每个点一行调用,注册可有可无」)。
@Suite("事件实例", .timeLimit(.minutes(1)))
struct LoopEventsTests {
    struct Bang: Error {}

    /// 按先后记下碰到的名字
    final class Trail: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func note(_ name: String) { lock.withLock { items.append(name) } }
        var all: [String] { lock.withLock { items } }
    }

    /// 能被 @Sendable 闭包改的一格
    final class Slot: @unchecked Sendable {
        var handle: LoopEvents.Handle?
    }

    private static let envelope = RequestEnvelope(system: "s")

    private static func boundary(step: Int = 1, hasSteer: Bool = false) -> StepBoundary {
        StepBoundary(step: step, stepLimit: 3, previous: nil, hasSteer: hasSteer)
    }

    @Test("同一个事件上的挂钩按注册先后,一个等完再发下一个;每个事件只收到自己那一种")
    func registrationOrder() async throws {
        let events = LoopEvents()
        let trail = Trail()
        events.on("甲") { (_: Thinking) in
            try await Task.sleep(for: .milliseconds(5))
            trail.note("甲")
        }
        events.on("乙") { (_: Thinking) in trail.note("乙") }
        events.on("丙") { (_: TextDelta) in trail.note("丙") }
        try await events.emit(Thinking(step: 1))
        #expect(trail.all == ["甲", "乙"])
        #expect(events.hookNames(for: Thinking.self) == ["甲", "乙"])
        #expect(events.hookNames(for: TextDelta.self) == ["丙"])
        #expect(events.hookNames(for: Executing.self).isEmpty)
    }

    @Test("给结论的点:认第一个不是没意见的,后面的不再问")
    func firstOpinionWins() async throws {
        let events = LoopEvents()
        let trail = Trail()
        events.on("一") { (_: CompactionWillRun) -> CompactionDecision in
            trail.note("一")
            return .noOpinion
        }
        events.on("二") { (_: CompactionWillRun) -> CompactionDecision in
            trail.note("二")
            return .skipCompaction
        }
        events.on("三") { (_: CompactionWillRun) -> CompactionDecision in
            trail.note("三")
            return .noOpinion
        }
        let decision = try await events.emit(CompactionWillRun(step: 1, envelope: Self.envelope))
        #expect(decision == .skipCompaction)
        #expect(trail.all == ["一", "二"])
    }

    @Test("没人挂、都只给了没意见:交回没意见,不通知的照常不抛")
    func nobodyListens() async throws {
        let events = LoopEvents()
        let asked = CompactionWillRun(step: 1, envelope: Self.envelope)
        events.on("不表态") { (_: CompactionWillRun) -> CompactionDecision in .noOpinion }
        #expect(try await events.emit(asked) == .noOpinion)
        try await events.emit(Thinking(step: 1))
    }

    @Test("改写类:全跑,后面的看到的是前一个改过的;没意见的不动")
    func rewritesChain() async throws {
        let events = LoopEvents()
        let seen = Trail()
        events.on("甲") { (event: ObservationWillRecord) -> ObservationEdit in
            seen.note(event.observation.text)
            return ObservationEdit(Observation(text: event.observation.text + "·甲"))
        }
        events.on("乙") { (event: ObservationWillRecord) -> ObservationEdit in
            seen.note(event.observation.text)
            return .noOpinion
        }
        events.on("丙") { (event: ObservationWillRecord) -> ObservationEdit in
            seen.note(event.observation.text)
            return ObservationEdit(Observation(text: event.observation.text + "·丙"))
        }
        let asked = ObservationWillRecord(step: 1, observation: Observation(text: "原"))
        let edit = try await events.emit(asked)
        #expect(seen.all == ["原", "原·甲", "原·甲"])
        #expect(asked.amended(by: edit).observation.text == "原·甲·丙")
    }

    @Test("加话类:全跑,按先后接起来;追加的条目带上是哪个挂钩加的")
    func additionsAccumulate() async throws {
        let events = LoopEvents()
        events.on("甲") { (_: InputDidArrive) -> AddedEntries in AddedEntries(["甲一"]) }
        events.on("乙") { (_: InputDidArrive) -> AddedEntries in AddedEntries(["乙一", "乙二"]) }
        let added = try await events.emit(InputDidArrive(text: "话", id: nil, seq: 1, opening: true))
        #expect(added.entries.map(\.text) == ["甲一", "乙一", "乙二"])
        #expect(added.entries.map(\.hook) == ["甲", "乙", "乙"])
    }

    @Test("运行中挂上一个:下一次调用就调;摘掉:从下一次起不调,摘两次不出事")
    func runtimeAddAndRemove() async throws {
        let events = LoopEvents()
        let trail = Trail()
        events.on("旧") { (_: Thinking) in trail.note("旧") }
        try await events.emit(Thinking(step: 1))
        let late = events.on("新") { (_: Thinking) in trail.note("新") }
        try await events.emit(Thinking(step: 2))
        #expect(trail.all == ["旧", "旧", "新"])
        #expect(events.hookNames(for: Thinking.self) == ["旧", "新"])
        late.remove()
        late.remove()
        try await events.emit(Thinking(step: 3))
        #expect(trail.all == ["旧", "旧", "新", "旧"])
        #expect(events.hookNames(for: Thinking.self) == ["旧"])
    }

    @Test("实例没了(干活 Agent 的实例随任务结束)之后再摘:什么都不做,不出事")
    func removeAfterInstanceGone() {
        var events: LoopEvents? = LoopEvents()
        let handle = events?.on("甲") { (_: Thinking) in }
        weak var gone = events
        events = nil
        #expect(gone == nil)
        handle?.remove()
    }

    @Test("发出途中摘掉排在后面的:这一回剩下的也不再调")
    func removedMidEmission() async throws {
        let events = LoopEvents()
        let trail = Trail()
        let slot = Slot()
        events.on("甲") { (_: Thinking) in slot.handle?.remove() }
        slot.handle = events.on("乙") { (_: Thinking) in trail.note("乙") }
        try await events.emit(Thinking(step: 1))
        #expect(trail.all.isEmpty)
    }

    @Test("收口的结论把前面并上来的加话带上;收了口,后面的不再问")
    func closingReplyKeepsEarlierAdditions() async throws {
        let events = LoopEvents()
        events.on("甲") { (_: StepBoundary) -> StepDecision in StepDecision(tail: TailAddition(perStep: ["甲的话"])) }
        events.on("乙") { (_: StepBoundary) -> StepDecision in .end(TurnEnding(stuck: false, reason: "乙说停")) }
        events.on("丙") { (_: StepBoundary) -> StepDecision in
            Issue.record("收了口就不该再问")
            return .noOpinion
        }
        let decision = try await events.emit(Self.boundary())
        #expect(decision.ending == TurnEnding(stuck: false, reason: "乙说停"))
        #expect(decision.tail == TailAddition(perStep: ["甲的话"]))
        #expect(decision.closes)
    }

    @Test("调用编排:前面定下的调用后面不再改,都定了就不再问")
    func callPlanMerges() async throws {
        let calls = ["a", "b", "c"].map { ToolCall(id: $0, name: "x", args: [:]) }
        let events = LoopEvents()
        let skipped = ToolResult(effect: .refused, detail: "甲拦下")
        events.on("甲") { (event: PlanCalls) -> CallPlan in CallPlan(of: event.calls.count, verdicts: [0: .skip(skipped)]) }
        events.on("乙") { (event: PlanCalls) -> CallPlan in
            CallPlan(of: event.calls.count, verdicts: [0: .run, 1: .runTogether, 2: .skip(.failure("乙拦下"))])
        }
        events.on("丙") { (_: PlanCalls) -> CallPlan in
            Issue.record("都定了就不该再问")
            return .noOpinion
        }
        let plan = try await events.emit(PlanCalls(step: 1, calls: calls))
        #expect(plan.verdicts[0] == .skip(skipped))
        #expect(plan.verdicts[1] == .runTogether)
        #expect(plan.verdicts[2] == .skip(.failure("乙拦下")))
        #expect(plan.closes)
    }

    @Test("挂钩抛错:包成带着挂钩名与事件名的错")
    func hookErrorCarriesNames() async throws {
        let events = LoopEvents()
        events.on("会出事的") { (_: StepBoundary) -> StepDecision in throw Bang() }
        do {
            _ = try await events.emit(Self.boundary())
            Issue.record("应当抛错")
        } catch let failure as LoopHookFailure {
            #expect(failure.hook == "会出事的")
            #expect(failure.event == StepBoundary.name)
            #expect(failure.underlying is Bang)
        }
    }

    @Test("二十二个事件各有固定的名字,互不相同;只通知的回 Void")
    func names() {
        let names = [
            RunDidStart.name, InputDidArrive.name, StepBoundary.name, CompactionWillRun.name, ObservationWillRecord.name,
            RequestWillSend.name, RequestDidFail.name, ReplyWillRecord.name, PlanCalls.name, CallWillExecute.name,
            ResultWillRecord.name, TurnWillEnd.name, TurnDidEnd.name, RunDidEnd.name,
            Thinking.name, TextDelta.name, Executing.name, ToolFinished.name, Appended.name, InputRead.name,
            RequestAppended.name, CompactionAppended.name,
        ]
        #expect(names.count == 22)
        #expect(Set(names).count == 22)
    }

    @Test("回复只能减:留下的调用得是原回复里的一段、顺序不变,文字得是原文删出来的")
    func replyEditValidation() {
        let calls = ["a", "b", "c"].map { ToolCall(id: $0, name: "x", args: [:]) }
        let original = AssistantMessage(text: "一二三四五", calls: calls)
        #expect(ReplyEdit(AssistantMessage(text: "一三五", calls: [calls[0], calls[2]])).validates(against: original))
        #expect(ReplyEdit(AssistantMessage(text: "", calls: [])).validates(against: original))
        #expect(!ReplyEdit(AssistantMessage(text: "一二三四六", calls: [calls[0]])).validates(against: original))  // 多了一个字
        #expect(!ReplyEdit(AssistantMessage(text: "一", calls: [calls[2], calls[0]])).validates(against: original))  // 顺序变了
        #expect(!ReplyEdit(AssistantMessage(text: "一", calls: [ToolCall(id: "z", name: "x", args: [:])])).validates(against: original))
    }
}
