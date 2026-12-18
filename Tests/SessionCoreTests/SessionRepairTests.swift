import Foundation
import Testing
@testable import SessionCore

// 补收尾:对照 DSH core/session/src/repair.ts。
// 崩溃留下的开放轮补缺失的工具错误结果、step/end、turn/end{interrupted};
// 分叉种子用 forked 原因;时间戳沿用最后一个真实事件;序号接着排。

@Suite("崩溃补收尾", .timeLimit(.minutes(1)))
struct SessionRepairTests {
    /// 崩溃日志:轮开着、步开着、助手消息带一次工具调用,tool/call 已记录但结果没落盘。
    private func makeCrashedLog() throws -> [SessionEvent] {
        let log = try SessionLog(id: "crash")
        try appendTurnStart(log, turn: 3)
        try appendStepStart(log, turn: 3, step: 0)
        let call = ToolCallBlock(id: "call-1", name: "read", arguments: "{}")
        try appendAssistant(log, turn: 3, step: 0, text: "", calls: [call])
        let callEvent = try appendToolCall(log, turn: 3, step: 0, callId: "call-1")
        _ = callEvent
        return log.snapshotEvents()
    }

    @Test("开着轮、开着步、已开始的工具调用没结果:补 TOOL_OUTCOME_UNKNOWN 结果、step/end、turn/end{interrupted}")
    func interruptedClosersForStartedCall() throws {
        let events = try makeCrashedLog()
        let closers = interruptedTurnClosers(events)
        #expect(closers.count == 3)
        let last = try #require(events.last)
        // 序号接着排;时间戳沿用最后一个真实事件。
        for (offset, closer) in closers.enumerated() {
            #expect(closer.seq.value == last.seq.value + 1 + offset)
            #expect(closer.time == last.time)
        }
        // 第一个是工具错误结果:outcome unknown、引用 tool/call、surfaceOp append。
        #expect(closers[0].type == "tool/result")
        guard case .toolResult(let result) = closers[0].data else { return }
        #expect(result.turn == 3 && result.step == 0)
        #expect(result.error?.code == TOOL_OUTCOME_UNKNOWN)
        #expect(result.error?.name == "ToolOutcomeUnknownError")
        #expect(result.message.isError == true)
        #expect(result.message.toolCallId == "call-1")
        #expect(closers[0].surfaceOp == .append)
        #expect(closers[0].sourceEventSeqs == [try SessionSeq(3)])
        #expect(result.message.id.hasPrefix("interrupted-tool-result-call-1-"))
        // 然后是步关、轮关。
        #expect(closers[1].data == .stepEnd(StepEndData(turn: 3, step: 0)))
        #expect(closers[2].data == .turnEnd(TurnEndData(turn: 3, reason: .interrupted)))
        // DSH 崩溃恢复的写回顺序(agent-loop/src/index.ts:806-820):补出的收尾先经持久化句柄
        // 落盘(序号接着持久日志排,时间戳原样保留),再以「持久日志 + 收尾」为种子构造会话;
        // 构造期在尾部补普通恢复标记。这里用种子路径重放同一条序。
        let resumed = try SessionLog(id: "resume", seed: events + closers)
        #expect(resumed.seq.value == events.count + closers.count + 1)
        // 收尾在日志里的形状与构造时逐条相同:时间戳沿用,没有别的事件混进来。
        let stored = Array(resumed.snapshotEvents()[events.count...].dropLast())
        #expect(stored == closers)
        #expect(stored.allSatisfy { $0.time == events.last?.time })
        // 尾部是构造期补的普通恢复标记(未 seeded 的种子日志都带一条)。
        #expect(resumed.snapshotEvents().last?.type == "session/end-seed")
    }

    @Test("没被记录为已开始的调用补 TOOL_NOT_STARTED,不带 sourceEventSeqs")
    func interruptedClosersForUnstartedCall() throws {
        let log = try SessionLog(id: "crash")
        try appendTurnStart(log, turn: 0)
        try appendStepStart(log, turn: 0, step: 0)
        let call = ToolCallBlock(id: "call-x", name: "write", arguments: "{}")
        try appendAssistant(log, turn: 0, step: 0, text: "", calls: [call])
        let events = log.snapshotEvents()
        let closers = interruptedTurnClosers(events)
        #expect(closers.count == 3)
        #expect(closers[0].type == "tool/result")
        guard case .toolResult(let result) = closers[0].data else { return }
        #expect(result.error?.code == TOOL_NOT_STARTED)
        #expect(result.error?.name == "ToolNotStartedError")
        #expect(closers[0].sourceEventSeqs == nil)
        #expect(result.message.id.hasPrefix("interrupted-tool-result-call-x-"))
    }

    @Test("平衡的日志不补任何收尾;轮关之后待定调用被清掉")
    func balancedLogNeedsNoClosers() throws {
        let log = try SessionLog(id: "ok")
        try appendOneTurn(log, turn: 0)
        #expect(interruptedTurnClosers(log.snapshotEvents()).isEmpty)
        #expect(interruptedTurnClosers([]).isEmpty)
    }

    @Test("分叉种子的收尾原因是 forked,措辞换成继承分支的说法")
    func forkedClosers() throws {
        let log = try SessionLog(id: "parent")
        try appendTurnStart(log, turn: 1)
        try appendStepStart(log, turn: 1, step: 0)
        let call = ToolCallBlock(id: "call-f", name: "read", arguments: "{}")
        try appendAssistant(log, turn: 1, step: 0, text: "", calls: [call])
        try appendToolCall(log, turn: 1, step: 0, callId: "call-f")
        let events = log.snapshotEvents()
        let seed = try buildForkSeed(events, boundary: events.last!.seq)
        // 种子 = 前缀 + 标记 + 三条 forked 收尾。
        #expect(seed.count == events.count + 4)
        #expect(seed[events.count].type == "session/end-seed")
        guard case .sessionEndSeed(let marker) = seed[events.count].data else { return }
        #expect(marker.inherited == true)
        #expect(seed[events.count + 1].type == "tool/result")
        guard case .toolResult(let result) = seed[events.count + 1].data else { return }
        #expect(result.message.id.hasPrefix("forked-tool-result-call-f-"))
        #expect(seed.last?.data == .turnEnd(TurnEndData(turn: 1, reason: .forked)))
    }
}
