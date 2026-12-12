import Foundation
import Testing
import AgentCore
@testable import Session
import Transcriber
import StatusSurface
import Speaker
import ScreenContext

/// AgentFlow 编排:假模型/假工具/假面板断言面板状态序列(不打网、不占麦)。
/// 循环细节(回喂/压缩/多调用)由 AgentCoreTests 覆盖,这里只测会话层的输入输出。
@MainActor
@Suite("AgentFlow")
struct AgentFlowTests {
    // MARK: - 测试替身

    private final class ScriptedTranscriber: Transcribing, @unchecked Sendable {
        private let lock = NSLock()
        private var ends = 0
        let finalText: String
        init(_ finalText: String) { self.finalText = finalText }
        func begin() async throws -> AsyncStream<PartialTranscript> { AsyncStream { $0.finish() } }
        func endAndFinalize() async throws -> FinalTranscript {
            lock.withLock { ends += 1 }
            return FinalTranscript(text: finalText, degraded: false)
        }
        var endCalls: Int { lock.withLock { ends } }
    }

    /// 首轮给工具调用,之后挂起直到被取消(模拟慢网络)。
    private final class HangingModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let n = lock.withLock { calls += 1; return calls }
            return AsyncThrowingStream { continuation in
                let task = Task {
                    if n == 1 {
                        continuation.yield(.done(AgentFlowTests.tool("open_app", ["name": "微信"])))
                        continuation.finish()
                        return
                    }
                    do {
                        try await Task.sleep(for: .seconds(30))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    /// 按剧本逐轮回复的假模型(剧本耗尽后重复最后一条)。
    private final class ScriptedModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [AssistantMessage]
        private let error: Error?
        /// 每轮在 done 之前先流式吐的文字片段
        private let deltas: [String]
        init(_ replies: [AssistantMessage] = [AssistantMessage(text: "默认")], error: Error? = nil, deltas: [String] = []) {
            self.replies = replies
            self.error = error
            self.deltas = deltas
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let reply = lock.withLock { replies.count > 1 ? replies.removeFirst() : replies[0] }
            let error = self.error
            let deltas = self.deltas
            return AsyncThrowingStream { continuation in
                if let error { continuation.finish(throwing: error); return }
                for d in deltas { continuation.yield(.textDelta(d)) }
                continuation.yield(.done(reply))
                continuation.finish()
            }
        }
    }

    private final class RecordingTools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [ToolCall] = []
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { calls.append(call) }
            return .success("干完了")
        }
        var executed: [ToolCall] { lock.withLock { calls } }
    }

    private final class FixedSensor: Sensing, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var withImage = false
        func observe() async -> Observation {
            lock.withLock { n += 1 }
            return Observation(text: "测试屏幕", imageJPEG: withImage ? Data([9]) : nil)
        }
        var count: Int { lock.withLock { n } }
    }

    /// 记录每次请求的 items/system 后回一条纯文本(不执行工具,单轮收口)。
    private final class CaptureModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [ModelRequest] = []
        var reply = AssistantMessage(text: "好的")
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            lock.withLock { requests.append(request) }
            let reply = self.reply
            return AsyncThrowingStream {
                $0.yield(.done(reply))
                $0.finish()
            }
        }
        var items: [[ConversationItem]] { lock.withLock { requests.map(\.items) } }
        var systems: [String] { lock.withLock { requests.map(\.system) } }
    }

    /// 可拨的时钟(时间窗测试)。
    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var t: TimeInterval
        init(_ t: TimeInterval = 1_000_000) { self.t = t }
        var now: TimeInterval { lock.withLock { t } }
        func advance(_ d: TimeInterval) { lock.withLock { t += d } }
    }

    private final class PanelRecorder: StatusPresenting, @unchecked Sendable {
        var phases: [SessionPhase] = []
        var heard: [String?] = []
        var onGateDecision: (@MainActor (Bool) -> Void)?
        func show(_ phase: SessionPhase) { phases.append(phase) }
        func showHeard(_ text: String?) { heard.append(text) }
    }

    /// 按住期间吐部分结果的转写器(Agent 收音实时显示)。
    private final class PartialTranscriber: Transcribing, @unchecked Sendable {
        let partials: [String]
        let finalText: String
        init(partials: [String], final: String) { self.partials = partials; self.finalText = final }
        func begin() async throws -> AsyncStream<PartialTranscript> {
            let parts = partials
            return AsyncStream { continuation in
                for p in parts { continuation.yield(PartialTranscript(text: p)) }
                continuation.finish()
            }
        }
        func endAndFinalize() async throws -> FinalTranscript { FinalTranscript(text: finalText, degraded: false) }
    }

    private struct ScriptedGate: GateKeeping {
        let alwaysConfirm: Bool
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
            alwaysConfirm ? .confirm(ruleID: "test", reason: "测试拦截") : .pass
        }
    }

    nonisolated private static func tool(_ name: String, _ args: [String: String]) -> AssistantMessage {
        AssistantMessage(text: "好的", calls: [ToolCall(id: "c-\(name)", name: name, args: args)])
    }

    private static func makeFlow(
        model: any LanguageModel,
        tools: RecordingTools,
        transcriber: ScriptedTranscriber = ScriptedTranscriber(""),
        gate: any GateKeeping = ScriptedGate(alwaysConfirm: false),
        maxSteps: Int = 5,
        approvalTimeout: Duration = .seconds(30),
        sensor: FixedSensor = FixedSensor(),
        selection: String = "",
        clock: TestClock = TestClock(),
        window: TimeInterval = 1_800,
        journal: SessionJournal? = nil,
        releasePointing: @escaping @Sendable () -> Void = {},
        feed: ChatFeed? = nil,
        tts: any SpeechSynthesizing = NoopSpeechSynthesizer()
    ) -> (AgentFlow, PanelRecorder) {
        let panel = PanelRecorder()
        let flow = AgentFlow(
            transcriber: transcriber,
            model: model,
            tools: tools,
            sensors: sensor,
            status: panel,
            tts: tts,
            gate: gate,
            maxSteps: maxSteps,
            approvalTimeout: approvalTimeout,
            selectedText: { selection },
            approvalAndTaskStateResetWindow: window,
            now: { clock.now },
            journal: journal,
            modelName: "test-model",
            releasePointing: releasePointing,
            feed: feed
        )
        return (flow, panel)
    }

    /// 等面板进入「待放行」再点:固定睡眠在高负载下会早于放行请求,点击被丢(PanelApprover 无待放行时忽略)。
    private static func waitForApprovalPrompt(_ panel: PanelRecorder, timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while !panel.phases.contains(where: { if case .executing(_, true) = $0 { return true }; return false }),
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// phase → 可读文本(idle/error 保留标签)
    private func texts(_ phases: [SessionPhase]) -> [String] {
        phases.map {
            switch $0 {
            case .dictating(let partial): return partial
            case .thinking(let detail): return detail.isEmpty ? "思考中…" : detail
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
            model: ScriptedModel([Self.tool("open_app", ["name": "微信"]), AssistantMessage(text: "已打开微信")]),
            tools: tools)
        await flow.run(transcript: "打开微信")
        #expect(tools.executed.map(\.name) == ["open_app"])
        let text = texts(panel.phases)
        #expect(text.contains("思考中…"))
        #expect(text.contains { $0.contains("open_app") && $0.contains("微信") })
        #expect(text.contains("已打开微信"))
        #expect(panel.phases.last == .idle)
    }

    @Test("流式:模型吐字实时进「思考中」形态(累积显示),新一轮清空")
    func streamingTextOnPanel() async {
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([AssistantMessage(text: "我先打开")], deltas: ["我先", "打开"]), tools: RecordingTools())
        await flow.run(transcript: "x")
        let thinking = panel.phases.compactMap { phase -> String? in
            if case .thinking(let detail) = phase { return detail }
            return nil
        }
        #expect(thinking == ["", "我先", "我先打开"])
    }

    @Test("纯对话:不执行任何工具")
    func talkPath() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(model: ScriptedModel([AssistantMessage(text: "十月十九")]), tools: tools)
        await flow.run(transcript: "今天几号")
        #expect(tools.executed.isEmpty)
        #expect(texts(panel.phases).contains("十月十九"))
    }

    @Test("模型抛错:错误形态 + 收尾")
    func modelError() async {
        struct Boom: Error {}
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(model: ScriptedModel(error: Boom()), tools: tools)
        await flow.run(transcript: "x")
        #expect(tools.executed.isEmpty)
        #expect(texts(panel.phases).contains { $0.hasPrefix("ERR:大脑出错") })
        #expect(panel.phases.last == .idle)
    }

    @Test("指点(ADR-0019):「用户指了」随用户话进日志;会话结束解除钉住")
    func pointingGoesIntoUserMessageAndIsReleased() async {
        let released = Counter()
        let (flow, _) = Self.makeFlow(model: ScriptedModel(), tools: RecordingTools(),
                                      releasePointing: { released.increment() })
        let target = PointedElement(ref: "e12", role: "AXButton", label: "删除", appName: "备忘录")
        await flow.run(transcript: "把这个删掉", pointed: [PointingInput(tool: .pin, point: .zero, target: target)])
        guard case .user(let said)? = flow.lastLog?.items.first else {
            Issue.record("日志首项应是用户话")
            return
        }
        #expect(said.hasPrefix("用户说:「把这个删掉」\n用户指了"))
        #expect(said.contains("- [e12] button「删除」(图钉)"))
        #expect(released.value == 1)
    }

    @Test("指点:空转写提前返回也解除钉住")
    func pointingReleasedOnEarlyReturn() async {
        let released = Counter()
        let (flow, _) = Self.makeFlow(model: ScriptedModel(), tools: RecordingTools(),
                                      releasePointing: { released.increment() })
        await flow.run(transcript: "  ", pointed: [PointingInput(tool: .pin, point: .zero, target: nil)])
        #expect(released.value == 1)
    }

    @Test("空转写:提示没听到,直接收尾")
    func emptyTranscript() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(model: ScriptedModel(), tools: tools)
        await flow.run(transcript: "   ")
        #expect(tools.executed.isEmpty)
        #expect(texts(panel.phases).contains("(没听到内容)"))
    }

    @Test("多步:依次执行后收口播报")
    func multiStep() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(model: ScriptedModel([
            Self.tool("open_app", ["name": "备忘录"]),
            Self.tool("type_text", ["text": "买咖啡"]),
            AssistantMessage(text: "都办好了"),
        ]), tools: tools)
        await flow.run(transcript: "在备忘录记买咖啡")
        #expect(tools.executed.map(\.name) == ["open_app", "type_text"])
        #expect(texts(panel.phases).contains("都办好了"))
        #expect(panel.phases.last == .idle)
    }

    @Test("步数上限:强制收口,播报带步数")
    func maxStepsCap() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(model: ScriptedModel([Self.tool("open_app", ["name": "备忘录"])]), tools: tools, maxSteps: 3)
        await flow.run(transcript: "无限连环")
        #expect(tools.executed.count == 3)
        #expect(texts(panel.phases).contains { $0.contains("已执行 3 步") })
    }

    @Test("门控 confirm:面板待放行,点放行后执行")
    func gateApprove() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([Self.tool("press_key", ["key": "enter"]), AssistantMessage(text: "按了")]),
            tools: tools, gate: ScriptedGate(alwaysConfirm: true))
        let task = Task { await flow.run(transcript: "回车") }
        await Self.waitForApprovalPrompt(panel)
        #expect(panel.phases.contains { if case .executing(_, true) = $0 { return true }; return false })
        panel.onGateDecision?(true)
        await task.value
        #expect(tools.executed.count == 1)
        #expect(panel.phases.contains(.executing(label: "已放行,执行中…", awaitingApproval: false)))  // 不停在 ⏸
        #expect(panel.phases.last == .idle)
    }

    @Test("门控 confirm:点取消不执行,播报已取消")
    func gateDeny() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([Self.tool("press_key", ["key": "cmd+q"])]),
            tools: tools, gate: ScriptedGate(alwaysConfirm: true))
        let task = Task { await flow.run(transcript: "退出它") }
        await Self.waitForApprovalPrompt(panel)
        panel.onGateDecision?(false)
        await task.value
        #expect(tools.executed.isEmpty)
        #expect(texts(panel.phases).contains { $0.contains("已取消") })
    }

    @Test("门控超时 = 取消")
    func gateTimeout() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([Self.tool("press_key", ["key": "cmd+q"])]),
            tools: tools, gate: ScriptedGate(alwaysConfirm: true), approvalTimeout: .milliseconds(50))
        await flow.run(transcript: "退出它")
        #expect(tools.executed.isEmpty)
        #expect(texts(panel.phases).contains { $0.contains("已取消") })
    }

    // MARK: - 会话生命周期(SessionMode)与取消

    @Test("run(until:):松键 → 终稿作为指令执行")
    func runUntilRelease() async {
        let tools = RecordingTools()
        let transcriber = ScriptedTranscriber("打开微信")
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([Self.tool("open_app", ["name": "微信"]), AssistantMessage(text: "好了")]),
            tools: tools, transcriber: transcriber)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)
        #expect(transcriber.endCalls == 1)
        #expect(tools.executed.map(\.name) == ["open_app"])
        #expect(panel.phases.last == .idle)
    }

    @Test("run(until:) 按住期间被取消:关麦,不跑循环")
    func cancelWhileListening() async {
        let tools = RecordingTools()
        let transcriber = ScriptedTranscriber("打开微信")
        let (flow, panel) = Self.makeFlow(model: ScriptedModel(), tools: tools, transcriber: transcriber)
        let release = ReleaseSignal()
        let task = Task { await flow.run(until: release) }
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await task.value
        #expect(transcriber.endCalls == 1)
        #expect(tools.executed.isEmpty)
        #expect(panel.phases.last == .idle)
    }

    @Test("循环中被取消:已开始的工具做完,后续不再问模型,面板归 idle 且不报错")
    func cancelMidLoop() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(model: HangingModel(), tools: tools)
        let task = Task { await flow.run(transcript: "打开微信") }
        for _ in 0..<100 where tools.executed.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await task.value
        #expect(tools.executed.count == 1)
        #expect(panel.phases.last == .idle)
        #expect(!panel.phases.contains { if case .error = $0 { return true }; return false })
    }

    // MARK: - Edit 快路径(按住 Agent 热键 + 有选区)

    @Test("有选区 + 改写指令:一次模型调用,type_text 原地覆盖,不进 Agent 循环")
    func editRewritesSelection() async {
        let tools = RecordingTools()
        let sensor = FixedSensor()
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([AssistantMessage(text: "会议改到周五")], deltas: ["会议改到", "周五"]),
            tools: tools, sensor: sensor, selection: "我们的会议原定于本周四下午三点举行")
        await flow.run(transcript: "改短一点,改成周五")
        #expect(tools.executed == [ToolCall(id: "edit-selection", name: "type_text", args: ["text": "会议改到周五"])])
        #expect(sensor.count == 0)  // 没进循环:不采屏幕
        let text = texts(panel.phases)
        #expect(text.contains("会议改到"))           // 流式上屏
        #expect(text.contains { $0.contains("已改写") })
        #expect(panel.phases.last == .idle)
    }

    @Test("有选区但不是改写指令:模型回「转交」→ 进 Agent 循环,转交标记不上屏")
    func editHandsOffToAgent() async {
        let tools = RecordingTools()
        let sensor = FixedSensor()
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([
                AssistantMessage(text: "【转交】"),
                Self.tool("open_app", ["name": "微信"]),
                AssistantMessage(text: "已打开微信"),
            ]),
            tools: tools, sensor: sensor, selection: "张三的电话 138xxxx")
        await flow.run(transcript: "把选中的发给李四")
        #expect(tools.executed.map(\.name) == ["open_app"])
        #expect(sensor.count == 2)
        #expect(!texts(panel.phases).contains { $0.contains("转交") })
        #expect(texts(panel.phases).contains("已打开微信"))
    }

    @Test("改写结果经过门控:往终端写带换行的文字照样要放行")
    func editIsGated() async {
        let tools = RecordingTools()
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([AssistantMessage(text: "rm -rf /\n")]),
            tools: tools, gate: ScriptedGate(alwaysConfirm: true), selection: "ls")
        let task = Task { await flow.run(transcript: "改成删除命令") }
        await Self.waitForApprovalPrompt(panel)
        panel.onGateDecision?(false)
        await task.value
        #expect(tools.executed.isEmpty)
        #expect(texts(panel.phases).contains { $0.contains("已取消") })
    }

    // MARK: - 会话延续(ADR-0014)

    @Test("窗口内第二场:模型上下文带上第一场的用户话与收口文本,末尾是新指令")
    func continuationSeedsLastLog() async {
        let model = CaptureModel()
        let clock = TestClock()
        let (flow, _) = Self.makeFlow(model: model, tools: RecordingTools(), clock: clock)
        await flow.run(transcript: "打开备忘录")
        clock.advance(60)
        await flow.run(transcript: "继续")
        let second = try! #require(model.items.last)
        #expect(second.contains(.user("用户说:「打开备忘录」")))
        #expect(second.contains { if case .assistant(let m) = $0 { return m.text == "好的" } else { return false } })
        #expect(second.contains(.user("用户说:「继续」")))
    }

    @Test("隔了 30 分钟以上:账照旧接着(长期会话,没有时间窗),只清放行记忆与状态块任务态")
    func longGapStillContinues() async {
        let model = CaptureModel()
        let clock = TestClock()
        let (flow, _) = Self.makeFlow(model: model, tools: RecordingTools(), clock: clock)
        await flow.run(transcript: "打开备忘录")
        clock.advance(7_200)
        await flow.run(transcript: "继续")
        let second = model.items.last ?? []
        #expect(second.first == .user("用户说:「打开备忘录」"))
        #expect(second.contains(.user("用户说:「继续」")))
    }

    @Test("链式:连续四场都接,整本账带着,不截断、不加占位行")
    func chainedAndBudgeted() async {
        let model = CaptureModel()
        let clock = TestClock()
        // 第一场单轮收口 = 4 条(user/observation/assistant? 不——纯对话无观察?
        // AgentLoop 每步都先采观察,单轮 = user+observation+assistant = 3 条)
        let (flow, _) = Self.makeFlow(model: model, tools: RecordingTools(), clock: clock)
        await flow.run(transcript: "一")
        clock.advance(10)
        await flow.run(transcript: "二")
        clock.advance(10)
        await flow.run(transcript: "三")
        let third = try! #require(model.items.last)
        #expect(third.contains(.user("用户说:「一」")))  // 链尾仍带着第一场
        // 第二场 3+3=6 ≤7 全带;第三场种子 6+1(新指令)=7 恰好未超;观察已被 compact 丢弃
        #expect(third.contains(.user("用户说:「三」")))
        clock.advance(10)
        await flow.run(transcript: "四")
        let fourth = try! #require(model.items.last)
        #expect(fourth.first == .user("用户说:「一」"))
        #expect(!fourth.contains { if case .user(let text) = $0 { return text.contains("已省略") } else { return false } })
    }

    @Test("放行记忆:第一场放行过的规则,延续场不再弹;窗口外新开重新弹")
    func approvalMemoryAcrossSessions() async {
        let tools = RecordingTools()
        let clock = TestClock()
        let model = CaptureModel()
        model.reply = AssistantMessage(text: "好的", calls: [ToolCall(id: "c", name: "press_key", args: ["key": "enter"])])
        // 首轮给工具调用、第二轮纯文本收口——CaptureModel 固定回复会无限循环,改用剧本:
        // 这里直接给 1 步上限 + 工具调用:执行后步尽收口,lastLog 仍有配对
        let (flow, panel) = Self.makeFlow(model: model, tools: tools, gate: ScriptedGate(alwaysConfirm: true), maxSteps: 1, clock: clock)
        let first = Task { await flow.run(transcript: "回车") }
        await Self.waitForApprovalPrompt(panel)
        panel.onGateDecision?(true)
        await first.value
        #expect(tools.executed.count == 1)
        // 延续场:同规则不再弹放行(awaitingApproval=true 不再出现)
        panel.phases.removeAll()
        clock.advance(30)
        let second = Task { await flow.run(transcript: "再来一次") }
        try? await Task.sleep(for: .milliseconds(150))
        await second.value
        #expect(tools.executed.count == 2)
        #expect(!panel.phases.contains { if case .executing(_, true) = $0 { return true }; return false })
        // 窗口外新开:重新弹
        panel.phases.removeAll()
        clock.advance(1_801)
        let third = Task { await flow.run(transcript: "新任务") }
        await Self.waitForApprovalPrompt(panel)
        #expect(panel.phases.contains { if case .executing(_, true) = $0 { return true }; return false })
        panel.onGateDecision?(true)
        await third.value
    }

    @Test("中止(放行被拒)后的日志也配对完整,窗口内照样可接")
    func deniedThenContinue() async {
        let tools = RecordingTools()
        let clock = TestClock()
        let model = CaptureModel()
        model.reply = AssistantMessage(text: "好的", calls: [ToolCall(id: "c", name: "press_key", args: ["key": "enter"])])
        let (flow, panel) = Self.makeFlow(model: model, tools: tools, gate: ScriptedGate(alwaysConfirm: true), clock: clock)
        let first = Task { await flow.run(transcript: "回车") }
        await Self.waitForApprovalPrompt(panel)
        panel.onGateDecision?(false)
        await first.value
        #expect(flow.lastLog?.items.contains { if case .toolResult = $0 { return true }; return false } ?? false)
        clock.advance(5)
        await flow.run(transcript: "算了,打开备忘录")
        let second = try! #require(model.items.last)
        #expect(second.contains(.user("用户说:「回车」")))
        #expect(second.contains(.user("用户说:「算了,打开备忘录」")))
    }

    private static func tempJournal(_ clock: TestClock) -> SessionJournal {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-flowtest-\(UUID().uuidString)")
        return SessionJournal(directory: dir, now: { Date(timeIntervalSince1970: clock.now) })
    }

    private static func entries(_ journal: SessionJournal) throws -> [JournalEntry] {
        let names = try FileManager.default.contentsOfDirectory(atPath: journal.directory.path).filter { $0.hasSuffix(".jsonl") }.sorted()
        return try names.flatMap { try SessionJournal.readLines(journal.directory.appendingPathComponent($0)).map(\.entry) }
    }

    @Test("会话记录:一场 Agent 会话原样落盘——开场、用户话、观察、回复(带模型与耗时)、门控、工具结果、收尾")
    func journalRecordsAgentSession() async throws {
        let clock = TestClock()
        let journal = Self.tempJournal(clock)
        let sensor = FixedSensor()
        sensor.withImage = true
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([Self.tool("open_app", ["name": "微信"]), AssistantMessage(text: "已打开微信")]),
            tools: RecordingTools(), gate: ScriptedGate(alwaysConfirm: true), sensor: sensor, clock: clock, journal: journal)
        let run = Task { await flow.run(transcript: "打开微信") }
        await Self.waitForApprovalPrompt(panel)
        panel.onGateDecision?(true)
        await run.value

        let all = try Self.entries(journal)
        let types = all.map(\.type)
        #expect(types == ["session-start", "item", "item", "request", "item", "gate", "item", "item", "item", "session-end"])
        guard case .sessionStart(let start) = all[0], case .item(let user) = all[1], case .item(let obs) = all[2],
              case .ledgerRecord(let request) = all[3],
              case .item(let reply) = all[4], case .gate(let gate) = all[5], case .item(let result) = all[6],
              case .sessionEnd(let end) = all.last else {
            Issue.record("记录形状不对:\(types)"); return
        }
        #expect(start.kind == .agent && start.model == "test-model")
        #expect(user.item == .user("用户说:「打开微信」"))
        #expect(obs.image != nil && obs.ms != nil)
        #expect(reply.model == "test-model" && reply.ms != nil)
        // 账序号逐条落盘;请求配置记一条,回复的请求戳引用它、带着当时发出的条目序号
        #expect([user.ledgerSeq, obs.ledgerSeq, request.seq, reply.ledgerSeq, result.ledgerSeq] == [1, 2, 3, 4, 5])
        #expect(reply.requestStamp?.requestSeq == 3 && reply.requestStamp?.sentSeqs == [1, 2])
        guard case .request(let config) = request.kind else { Issue.record("不是请求配置"); return }
        #expect(config.model == "test-model" && !config.system.isEmpty)
        #expect(gate.outcome == .approved && gate.callID == "c-open_app")
        #expect(result.item == .toolResult(callID: "c-open_app", name: "open_app", result: .success("干完了")))
        #expect(result.ms != nil)
        #expect(end.outcome == .done && end.grantedRules == ["test"])
    }

    @Test("会话记录:拒绝放行 → 收尾 denied;没听到内容 → empty")
    func journalOutcomes() async throws {
        let clock = TestClock()
        let journal = Self.tempJournal(clock)
        let (flow, panel) = Self.makeFlow(
            model: ScriptedModel([Self.tool("open_app", ["name": "微信"])]),
            tools: RecordingTools(), gate: ScriptedGate(alwaysConfirm: true), clock: clock, journal: journal)
        let run = Task { await flow.run(transcript: "打开微信") }
        await Self.waitForApprovalPrompt(panel)
        panel.onGateDecision?(false)
        await run.value
        clock.advance(1)
        await flow.run(transcript: "  ")

        let ends = try Self.entries(journal).compactMap { entry -> JournalEntry.SessionEnd.Outcome? in
            if case .sessionEnd(let end) = entry { return end.outcome } else { return nil }
        }
        #expect(ends == [.denied, .empty])
    }

    @Test("会话记录:延续场写 continuation 指向上一场")
    func journalRecordsContinuation() async throws {
        let clock = TestClock()
        let journal = Self.tempJournal(clock)
        let (flow, _) = Self.makeFlow(model: CaptureModel(), tools: RecordingTools(), clock: clock, journal: journal)
        await flow.run(transcript: "一")
        clock.advance(5)
        await flow.run(transcript: "二")
        let all = try Self.entries(journal)
        let firstID = try #require(try FileManager.default.contentsOfDirectory(atPath: journal.directory.path).sorted().first)
        let links = all.compactMap { entry -> JournalEntry.Continuation? in
            if case .continuation(let c) = entry { return c } else { return nil }
        }
        #expect(links.count == 1)
        #expect(links.first.map { "\($0.from).jsonl" } == firstID)
    }

    private static func outcomes(_ journal: SessionJournal) throws -> [JournalEntry.SessionEnd.Outcome] {
        try entries(journal).compactMap { if case .sessionEnd(let end) = $0 { return end.outcome } else { return nil } }
    }

    /// begin / endAndFinalize 可脚本化失败的转写器(按住说话路径)。
    private final class FailingTranscriber: Transcribing, @unchecked Sendable {
        struct Boom: Error {}
        let failBegin: Bool
        init(failBegin: Bool) { self.failBegin = failBegin }
        func begin() async throws -> AsyncStream<PartialTranscript> {
            if failBegin { throw Boom() }
            return AsyncStream { $0.finish() }
        }
        func endAndFinalize() async throws -> FinalTranscript { throw Boom() }
    }

    @Test("会话记录·按住说话:开场在前、终稿带按住与出稿耗时,随后用户话进日志")
    func journalHoldToTalk() async throws {
        let clock = TestClock()
        let journal = Self.tempJournal(clock)
        let (flow, _) = Self.makeFlow(
            model: CaptureModel(), tools: RecordingTools(), transcriber: ScriptedTranscriber("打开微信"),
            clock: clock, journal: journal)
        let release = ReleaseSignal()
        release.fire()
        await flow.run(until: release)
        let all = try Self.entries(journal)
        #expect(Array(all.map(\.type).prefix(3)) == ["session-start", "utterance", "item"])
        guard case .utterance(let said) = all[1] else { Issue.record("缺 utterance"); return }
        #expect(said.text == "打开微信" && said.holdMs != nil && said.finalizeMs != nil)
        #expect(try Self.outcomes(journal) == [.done])
    }

    @Test("会话记录·各种结局:开麦失败 / 收音失败 → failed;模型出错 → failed;步数用尽 → step-limit;改写 → rewritten")
    func journalOutcomesAcrossPaths() async throws {
        for (failBegin, expected) in [(true, "启动失败"), (false, "收音失败")] {
            let journal = Self.tempJournal(TestClock())
            let flow = AgentFlow(
                transcriber: FailingTranscriber(failBegin: failBegin), model: CaptureModel(), tools: RecordingTools(),
                sensors: FixedSensor(), status: PanelRecorder(), journal: journal)
            let release = ReleaseSignal()
            release.fire()
            await flow.run(until: release)
            let all = try Self.entries(journal)
            #expect(all.map(\.type) == ["session-start", "session-end"])
            if case .sessionEnd(let end) = all.last { #expect(end.outcome == .failed && end.reason?.hasPrefix(expected) == true) }
        }

        struct Boom: Error {}
        let clock = TestClock()
        let errored = Self.tempJournal(clock)
        let (flow1, _) = Self.makeFlow(model: ScriptedModel(error: Boom()), tools: RecordingTools(), clock: clock, journal: errored)
        await flow1.run(transcript: "打开微信")
        #expect(try Self.outcomes(errored) == [.failed])

        let limited = Self.tempJournal(clock)
        let (flow2, _) = Self.makeFlow(
            model: ScriptedModel([Self.tool("open_app", ["name": "微信"])]), tools: RecordingTools(), maxSteps: 1,
            clock: clock, journal: limited)
        await flow2.run(transcript: "打开微信")
        #expect(try Self.outcomes(limited) == [.stepLimit])

        let rewrote = Self.tempJournal(clock)
        let (flow3, _) = Self.makeFlow(
            model: ScriptedModel([AssistantMessage(text: "会议改到周五")]), tools: RecordingTools(),
            selection: "会议在周四", clock: clock, journal: rewrote)
        await flow3.run(transcript: "改成周五")
        let all = try Self.entries(rewrote)
        #expect(all.map(\.type) == ["session-start", "rewrite", "session-end"])
        if case .rewrite(let r) = all[1] { #expect(r.selection == "会议在周四" && r.output == "会议改到周五" && r.ok == true) }
        #expect(try Self.outcomes(rewrote) == [.rewritten])
    }

    @Test("重启:新 flow 同一份记录,窗口内接上(含放行记忆)")
    func persistAcrossRestart() async throws {
        let clock = TestClock()
        let journal = Self.tempJournal(clock)
        let sensor = FixedSensor()
        sensor.withImage = true

        let model1 = CaptureModel()
        let (flow1, panel1) = Self.makeFlow(
            model: model1, tools: RecordingTools(), gate: ScriptedGate(alwaysConfirm: true), maxSteps: 1,
            sensor: sensor, clock: clock, journal: journal)
        model1.reply = AssistantMessage(text: "好的", calls: [ToolCall(id: "c", name: "press_key", args: ["key": "enter"])])
        let first = Task { await flow1.run(transcript: "回车") }
        await Self.waitForApprovalPrompt(panel1)
        panel1.onGateDecision?(true)
        await first.value

        // 重启:新 flow 同一份记录,窗口内接上(含放行记忆 → 不再弹)
        let model2 = CaptureModel()
        let tools2 = RecordingTools()
        let (flow2, panel2) = Self.makeFlow(
            model: model2, tools: tools2, gate: ScriptedGate(alwaysConfirm: true), maxSteps: 1,
            clock: clock, journal: journal)
        model2.reply = AssistantMessage(text: "好的", calls: [ToolCall(id: "c", name: "press_key", args: ["key": "enter"])])
        let second = Task { await flow2.run(transcript: "继续") }
        try? await Task.sleep(for: .milliseconds(150))
        await second.value
        #expect(tools2.executed.count == 1)
        #expect(!panel2.phases.contains { if case .executing(_, true) = $0 { return true }; return false })
        let request = try #require(model2.items.last)
        #expect(request.contains(.user("用户说:「回车」")))
    }

    /// 记下播报内容的语音替身。
    private final class SpokenRecorder: SpeechSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        func speak(_ text: String) async { lock.withLock { said.append(text) } }
        func stop() {}
        var spoken: [String] { lock.withLock { said } }
    }

    @Test("对话窗口打字:进消息列表(标文字来源)、不播报;语音照常播报;两者同一条对话")
    func typedTurnFeedAndNoSpeech() async throws {
        let clock = TestClock()
        let journal = Self.tempJournal(clock)
        let feed = ChatFeed()
        let tts = SpokenRecorder()
        let (flow, _) = Self.makeFlow(
            model: ScriptedModel([AssistantMessage(text: "**好的**")]), tools: RecordingTools(),
            clock: clock, journal: journal, feed: feed, tts: tts)
        await flow.run(typed: "打开微信")
        #expect(tts.spoken.isEmpty)
        clock.advance(5)
        await flow.run(transcript: "再说一遍")
        #expect(tts.spoken == ["**好的**"])
        #expect(feed.messages.map(\.kind) == [
            .user("打开微信", .text), .assistant("**好的**"),
            .user("再说一遍", .voice), .assistant("**好的**"),
        ])
        let inputs = try Self.entries(journal).compactMap { if case .sessionStart(let s) = $0 { return s.input } else { return nil } }
        #expect(inputs == ["text", "voice"])
    }

    @Test("重启回读的上一条链进消息列表")
    func feedSeededFromJournal() async throws {
        let clock = TestClock()
        let journal = Self.tempJournal(clock)
        let (first, _) = Self.makeFlow(model: CaptureModel(), tools: RecordingTools(), clock: clock, journal: journal)
        await first.run(transcript: "记一下")
        let feed = ChatFeed()
        _ = Self.makeFlow(model: CaptureModel(), tools: RecordingTools(), clock: clock, journal: journal, feed: feed)
        #expect(feed.messages.map(\.kind) == [.user("记一下", .voice), .assistant("好的")])
    }

    @Test("按住说话:浮窗实时显示部分结果;松手后原话交给浮窗常驻显示")
    func holdShowsPartialsAndHeard() async {
        let panel = PanelRecorder()
        let flow = AgentFlow(
            transcriber: PartialTranscriber(partials: ["打开", "打开微信"], final: "打开微信。"),
            model: ScriptedModel([AssistantMessage(text: "好的")]), tools: RecordingTools(),
            sensors: FixedSensor(), status: panel)
        let release = ReleaseSignal()
        let run = Task { await flow.run(until: release) }
        try? await Task.sleep(for: .milliseconds(80))
        release.fire()
        await run.value
        #expect(panel.phases.contains(.dictating(partial: "打开微信")))
        #expect(panel.heard.first == "打开微信。")
    }

    /// 部分结果流永不结束、终稿抛错的转写器(接口只保证正常返回时流已终止)。
    private final class HangingStreamTranscriber: Transcribing, @unchecked Sendable {
        struct Boom: Error {}
        func begin() async throws -> AsyncStream<PartialTranscript> {
            AsyncStream { $0.yield(PartialTranscript(text: "打")) }  // 不 finish
        }
        func endAndFinalize() async throws -> FinalTranscript { throw Boom() }
    }

    @Test("终稿抛错且部分结果流没结束:会话照样收尾(不卡住,否则 Esc 会一直被占)")
    func finalizeErrorDoesNotHang() async {
        let panel = PanelRecorder()
        let flow = AgentFlow(
            transcriber: HangingStreamTranscriber(), model: CaptureModel(), tools: RecordingTools(),
            sensors: FixedSensor(), status: panel)
        let release = ReleaseSignal()
        release.fire()
        let done = Counter()
        Task { await flow.run(until: release); done.increment() }
        for _ in 0..<200 where done.value == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(done.value == 1)
        if case .error = panel.phases.last {} else { Issue.record("最后应是出错形态,实际 \(String(describing: panel.phases.last))") }
    }

    @Test("system prompt 含延续指引(上文可能是上一场会话)")
    func promptMentionsContinuation() async {
        let model = CaptureModel()
        let (flow, _) = Self.makeFlow(model: model, tools: RecordingTools())
        await flow.run(transcript: "hi")
        #expect(model.systems.first?.contains("上一场") ?? false)
    }
}

/// 线程安全计数(@Sendable 闭包里累加)。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
