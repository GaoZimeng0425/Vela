import Foundation
import Testing
import SessionCore
@testable import AgentCore

/// 思考回传(ADR-0026 第 5 节):循环这边重建回复的两处(截断丢调用、调用编号去重)不丢思考;估算把思考算进去
@Suite("思考回传:循环不丢思考", .timeLimit(.minutes(1)))
struct ReasoningCarryLoopTests {

    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    private static let task = [OpeningInput(id: nil, text: "任务")]

    private func replies(_ session: SessionLog) -> [AssistantMessage] {
        session.loggedItems.compactMap { item in
            if case .assistant(let message) = item { return message }
            return nil
        }
    }

    @Test("输出被截断:调用全部不留,思考照旧留在账上")
    func truncatedKeepsReasoning() async throws {
        let call = ToolCall(id: "a", name: "click", args: [:])
        let reply = AssistantMessage(text: "写到一半", calls: [call], reasoning: "先想一想")
        let model = ScriptedLoopModel([.truncated(reply, deltas: ["写"])])
        // 调用被丢掉,不会真执行;给个普通替身就行
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: ["click"], calm: ["click"]), sensors: nil, system: "sys")
        let session = try makeSession()
        let outcome = try await loop.run(session, opening: Self.task)
        #expect(outcome.truncated)
        #expect(outcome.droppedCalls == 1)
        #expect(replies(session) == [AssistantMessage(text: "写到一半", reasoning: "先想一想")])
    }

    @Test("两步用了同一个调用编号:第二步改号,思考两条都还在")
    func uniquingKeepsReasoning() async throws {
        let call = ToolCall(id: "same", name: "click", args: [:])
        var first = ScriptedBeat(reply: AssistantMessage(text: "一", calls: [call], reasoning: "想一"))
        var second = ScriptedBeat(reply: AssistantMessage(text: "二", calls: [call], reasoning: "想二"))
        first.deltas = []
        second.deltas = []
        let model = ScriptedLoopModel([first, second, .say("完")])
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: ["click"], calm: ["click"]), sensors: nil, system: "sys")
        let session = try makeSession()
        _ = try await loop.run(session, opening: Self.task)
        let replies = replies(session)
        #expect(replies.map { $0.calls.map(\.id) } == [["same"], ["same_2"], []])
        #expect(replies.map(\.reasoning) == ["想一", "想二", nil])
    }

    @Test("挂钩在回复入账前做减法:丢调用、删字都照它,思考不归它改,照原回复留着")
    func hookEditKeepsReasoning() async throws {
        let call = ToolCall(id: "a", name: "click", args: [:])
        let reply = AssistantMessage(text: "先看一下", calls: [call], reasoning: "想一想")
        var beat = ScriptedBeat(reply: reply)
        beat.deltas = []
        let events = LoopEvents()
        events.on("精简") { (event: ReplyWillRecord) -> ReplyEdit in
            ReplyEdit(AssistantMessage(text: "看一下", calls: [], reasoning: "挂钩自己编的"))
        }
        let model = ScriptedLoopModel([beat, .say("好")])
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: ["click"], calm: ["click"]), sensors: nil, system: "sys", events: events)
        let session = try makeSession()
        _ = try await loop.run(session, opening: Self.task)
        // 调用被减掉之后这一步没有调用,循环就此收口:日志里只有这一条
        #expect(replies(session) == [AssistantMessage(text: "看一下", reasoning: "想一想")])
    }

    @Test("估算:回复里的思考也算进去(它也发回模型)")
    func estimatorCountsReasoning() {
        let estimator = TokenEstimator(asciiCharsPerToken: 3, imageTokens: 100, messageOverheadTokens: 0)
        #expect(estimator.tokens(of: .assistant(AssistantMessage(text: "abcd"))) == 2)
        #expect(estimator.tokens(of: .assistant(AssistantMessage(text: "abcd", reasoning: "efgh"))) == 4)
    }
}
