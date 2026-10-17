import Testing
@testable import Session
@testable import Brain
@testable import Tools
import Transcriber
import StatusSurface
import Speaker

/// AgentFlow 编排:假大脑/假工具/假面板断言状态机(不打网、不占麦)。
@MainActor
@Suite("AgentFlow")
struct AgentFlowTests {
    // MARK: - 测试替身

    /// 假转写器:endAndFinalize 返回预置文本
    private final class ScriptedTranscriber: Transcribing, @unchecked Sendable {
        let finalText: String
        init(_ finalText: String) { self.finalText = finalText }
        func begin() async throws -> AsyncStream<PartialTranscript> { AsyncStream { $0.finish() } }
        func endAndFinalize() async throws -> String { finalText }
    }

    /// 假大脑:按脚本返回决策或抛错
    private struct ScriptedBrain: Thinking {
        let decision: AgentDecision?
        let error: Error?
        func decide(transcript: String, context: ContextPack) async throws -> AgentDecision {
            if let error { throw error }
            return decision ?? .talk("默认")
        }
    }

    /// 假工具:记录动作
    private final class RecordingTools: ToolExecuting, @unchecked Sendable {
        var actions: [AgentAction] = []
        let ok: Bool
        init(ok: Bool = true) { self.ok = ok }
        func execute(_ action: AgentAction) async -> ToolResult {
            actions.append(action)
            return ok ? .success("干完了") : .failure("没干成")
        }
    }

    private final class PanelRecorder: StatusPresenting, @unchecked Sendable {
        var phases: [SessionPhase] = []
        func show(_ phase: SessionPhase) { phases.append(phase) }
    }

    private static func makeFlow(
        transcript: String,
        brain: any Thinking,
        tools: RecordingTools
    ) -> (AgentFlow, PanelRecorder) {
        let panel = PanelRecorder()
        let flow = AgentFlow(
            transcriber: ScriptedTranscriber(transcript),
            brain: brain,
            tools: tools,
            status: panel,
            sound: NoopSoundFeedback(),
            contextProvider: { ContextPack(frontmostApp: "测试", windowTitle: "") }
        )
        return (flow, panel)
    }

    private func texts(_ phases: [SessionPhase]) -> [String] {
        phases.map {
            if case .dictating(let partial) = $0 { return partial }
            if case .error(let message) = $0 { return "ERR:\(message)" }
            return "idle"
        }
    }

    // MARK: - 用例

    @Test("有工具决策:思考→执行→播报→收尾")
    func toolPath() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            transcript: "打开微信",
            brain: ScriptedBrain(decision: AgentDecision(say: "好的", tool: "open_app", args: ["name": "微信"]), error: nil),
            tools: tools
        )
        await flow.run(transcript: "打开微信")
        #expect(tools.actions.count == 1)
        #expect(tools.actions[0].tool == "open_app")
        #expect(texts(panel.phases).contains("🤔 思考中…"))
        #expect(texts(panel.phases).contains("⚙️ open_app…"))
        #expect(texts(panel.phases).last(where: { $0 != "idle" })?.contains("好的") == true)
        #expect(panel.phases.last == .idle)  // 最终收尾淡出
    }

    @Test("纯对话:不执行任何工具")
    func talkPath() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            transcript: "今天几号",
            brain: ScriptedBrain(decision: .talk("十月十七"), error: nil),
            tools: tools
        )
        await flow.run(transcript: "今天几号")
        #expect(tools.actions.isEmpty)
        #expect(texts(panel.phases).contains("十月十七"))
    }

    @Test("大脑抛错:错误形态 + 收尾")
    func brainError() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            transcript: "x",
            brain: ScriptedBrain(decision: nil, error: ThinkingError.noAPIKey),
            tools: tools
        )
        await flow.run(transcript: "x")
        #expect(tools.actions.isEmpty)
        #expect(texts(panel.phases).contains { $0.hasPrefix("ERR:大脑出错") })
        #expect(panel.phases.last == .idle)
    }

    @Test("空转写:提示没听到,直接收尾")
    func emptyTranscript() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            transcript: "   ",
            brain: ScriptedBrain(decision: nil, error: nil),
            tools: tools
        )
        await flow.run(transcript: "   ")
        #expect(tools.actions.isEmpty)
        #expect(texts(panel.phases).contains("(没听到内容)"))
    }
}

extension Array {
    fileprivate func contains(where predicate: (Element) -> Bool) -> Bool {
        first(where: predicate) != nil
    }
}
