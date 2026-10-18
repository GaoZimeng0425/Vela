import Foundation
import Testing
@testable import Session
@testable import Brain
@testable import Tools
@testable import GateKeeper
import ScreenContext
import Transcriber
import StatusSurface
import Speaker

/// AgentFlow 编排:假大脑/假工具/假面板断言状态机(不打网、不占麦)。
@MainActor
@Suite("AgentFlow")
struct AgentFlowTests {
    // MARK: - 测试替身

    private final class ScriptedTranscriber: Transcribing, @unchecked Sendable {
        let finalText: String
        init(_ finalText: String) { self.finalText = finalText }
        func begin() async throws -> AsyncStream<PartialTranscript> { AsyncStream { $0.finish() } }
        func endAndFinalize() async throws -> String { finalText }
    }

    private struct ScriptedBrain: Thinking {
        let decision: AgentDecision?
        let error: Error?
        func decide(transcript: String, turns: [AgentTurn], context: ContextPack) async throws -> AgentDecision {
            if let error { throw error }
            // 多步语义:首轮出剧本决策;工具结果回喂后收口
            if turns.isEmpty { return decision ?? .talk("默认") }
            return .talk("完成")
        }
    }

    /// 按剧本逐轮出决策的多步假大脑(最后一轮永远收口)
    private final class SequencedBrain: Thinking, @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [AgentDecision]
        private var seenTurnsCounts: [Int] = []
        init(steps: [AgentDecision]) { self.steps = steps }
        func decide(transcript: String, turns: [AgentTurn], context: ContextPack) async throws -> AgentDecision {
            lock.withLock {
                seenTurnsCounts.append(turns.count)
                if steps.count > 1 { return steps.removeFirst() }
                return steps[0]
            }
        }
        var turnCounts: [Int] { lock.withLock { seenTurnsCounts } }
    }

    /// 计数上下文采集次数(验证每轮重采)
    private final class CountingProvider {
        private let lock = NSLock()
        private var count = 0
        var calls: Int { lock.withLock { count } }
        func next() -> ContextPack {
            lock.withLock { count += 1 }
            return ContextPack(frontmostApp: "测试", frontmostBundleID: "com.test.app")
        }
    }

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
        var onGateDecision: (@MainActor (Bool) -> Void)?
        func show(_ phase: SessionPhase) { phases.append(phase) }
    }

    /// 恒 confirm / 恒 pass 的假门控
    private struct ScriptedGate: GateKeeping {
        let alwaysConfirm: Bool
        func verdict(for action: (tool: String, args: [String: String]), frontmostBundleID: String?) -> Verdict {
            alwaysConfirm ? .confirm(ruleID: "test", reason: "测试拦截") : .pass
        }
    }

    private static func makeFlow(
        transcript: String,
        brain: any Thinking,
        tools: RecordingTools,
        gate: any GateKeeping = ScriptedGate(alwaysConfirm: false)
    ) -> (AgentFlow, PanelRecorder) {
        let panel = PanelRecorder()
        let flow = AgentFlow(
            transcriber: ScriptedTranscriber(transcript),
            brain: brain,
            tools: tools,
            status: panel,
            sound: NoopSoundFeedback(),
            tts: NoopSpeechSynthesizer(),
            gate: gate,
            contextProvider: { ContextPack(frontmostApp: "测试", frontmostBundleID: "com.test.app", windowTitle: "") }
        )
        return (flow, panel)
    }

    /// phase → 可读文本(thinking/executing/speaking/dictating 的文案;idle/error 保留标签)
    private func texts(_ phases: [SessionPhase]) -> [String] {
        phases.map {
            switch $0 {
            case .dictating(let partial): return partial
            case .thinking: return "思考中…"
            case .executing(let label, _): return label
            case .speaking(let text): return text
            case .error(let message): return "ERR:\(message)"
            case .idle: return "idle"
            }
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
        let text = texts(panel.phases)
        #expect(text.contains("思考中…"))
        #expect(text.contains { $0.contains("open_app") && $0.contains("微信") })
        #expect(text.contains { $0.contains("好的") || $0.contains("完成") })  // 播报(首步 or 收口)
        #expect(panel.phases.last == .idle)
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

    @Test("多步循环:工具结果回喂,每轮重采上下文,收口播报")
    func multiStepLoop() async {
        final class Tools2: ToolExecuting, @unchecked Sendable {
            private let lock = NSLock()
            private var executed: [String] = []
            func execute(_ action: AgentAction) async -> ToolResult {
                lock.withLock { executed.append(action.tool) }
                return .success("第\(lock.withLock { executed.count })步完成")
            }
            var done: [String] { lock.withLock { executed } }
        }
        let brain = SequencedBrain(steps: [
            AgentDecision(say: "先打开", tool: "open_app", args: ["name": "备忘录"]),
            AgentDecision(say: "再打字", tool: "type_text", args: ["text": "买咖啡"]),
            AgentDecision(say: "都办好了", tool: nil),
        ])
        let counting = CountingProvider()
        let panel = PanelRecorder()
        let tools = Tools2()
        let flow = AgentFlow(
            transcriber: ScriptedTranscriber(""),
            brain: brain,
            tools: tools,
            status: panel,
            sound: NoopSoundFeedback(),
            tts: NoopSpeechSynthesizer(),
            contextProvider: { counting.next() }
        )
        await flow.run(transcript: "在备忘录记买咖啡")
        #expect(tools.done == ["open_app", "type_text"])       // 两步都执行了
        #expect(counting.calls == 3)                            // 每轮重采(3 次问脑)
        #expect(brain.turnCounts == [0, 2, 4])                  // 历史正确累积(决策+结果各 1 条/步)
        #expect(texts(panel.phases).contains("都办好了"))       // 收口播报
        #expect(panel.phases.last == .idle)
    }

    @Test("步数上限:大脑一直要工具也只执行 maxSteps 步后强制收口")
    func maxStepsCap() async {
        let brain = SequencedBrain(steps: [AgentDecision(say: "再来", tool: "open_app", args: ["name": "备忘录"])])
        let counting = CountingProvider()
        let panel = PanelRecorder()
        final class CountingTools: ToolExecuting, @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func execute(_ action: AgentAction) async -> ToolResult {
                lock.withLock { n += 1 }
                return .success("ok")
            }
            var count: Int { lock.withLock { n } }
        }
        let tools = CountingTools()
        let flow = AgentFlow(
            transcriber: ScriptedTranscriber(""),
            brain: brain,
            tools: tools,
            status: panel,
            maxSteps: 3,
            contextProvider: { counting.next() }
        )
        await flow.run(transcript: "无限连环")
        #expect(tools.count == 3)                               // 被上限截停
        #expect(counting.calls == 3)
        #expect(texts(panel.phases).contains { $0.contains("已执行 3 步") })
    }

    @Test("门控 confirm:面板待放行,点放行后执行")
    func gateApprove() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            transcript: "回车",
            brain: ScriptedBrain(decision: AgentDecision(say: "好", tool: "press_key", args: ["key": "enter"]), error: nil),
            tools: tools,
            gate: ScriptedGate(alwaysConfirm: true)
        )
        let task = Task { await flow.run(transcript: "回车") }
        // 等 executing(awaitingApproval) 挂上,再模拟用户点「放行」
        try? await Task.sleep(for: .milliseconds(150))
        #expect(panel.phases.contains { if case .executing(_, true) = $0 { return true }; return false })
        panel.onGateDecision?(true)
        await task.value
        #expect(tools.actions.count == 1)  // 放行后真的执行了
        #expect(panel.phases.last == .idle)
    }

    @Test("门控 confirm:点取消不执行,播报已取消")
    func gateDeny() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            transcript: "退出它",
            brain: ScriptedBrain(decision: AgentDecision(say: "好", tool: "press_key", args: ["key": "cmd+q"]), error: nil),
            tools: tools,
            gate: ScriptedGate(alwaysConfirm: true)
        )
        let task = Task { await flow.run(transcript: "退出它") }
        try? await Task.sleep(for: .milliseconds(150))
        panel.onGateDecision?(false)
        await task.value
        #expect(tools.actions.isEmpty)  // 取消 = 没执行
        #expect(texts(panel.phases).contains { $0.contains("已取消") })
    }
}

extension Array {
    fileprivate func contains(where predicate: (Element) -> Bool) -> Bool {
        first(where: predicate) != nil
    }
}
