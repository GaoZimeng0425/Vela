import Foundation
import AgentCore
import Transcriber
import StatusSurface
import Speaker

/// Agent 会话编排(spec §3.3):收音 → AgentLoop → 播报。
///
/// 本类只管「这次会话的输入输出」:用户原话进日志、循环事件映射到面板、收口播报。
/// 循环本身在 AgentCore.AgentLoop;门控是执行器中间件(GatedExecutor + PanelApprover),
/// 每次 run 新建 = 会话内放行记忆天然按会话隔离(ADR-0008)。
@MainActor
public final class AgentFlow {
    private let transcriber: any Transcribing
    private let model: any LanguageModel
    private let tools: any ToolExecuting
    private let sensors: any Sensing
    private let status: any StatusPresenting
    private let sound: any FeedbackSounding
    private let tts: any SpeechSynthesizing
    private let gate: any GateKeeping
    private let approver: PanelApprover
    /// 执行时刻的前台 bundle id(门控终端规则用;组装层注入)
    private let frontmostBundleID: @Sendable () async -> String?
    /// 多步上限(防大脑无限连环;到达即收口播报)
    private let maxSteps: Int
    private var isRunning = false

    public init(
        transcriber: any Transcribing,
        model: any LanguageModel,
        tools: any ToolExecuting,
        sensors: any Sensing,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        tts: any SpeechSynthesizing = NoopSpeechSynthesizer(),
        gate: any GateKeeping = RuleTableGateKeeper(),
        maxSteps: Int = 5,
        approvalTimeout: Duration = .seconds(30),
        frontmostBundleID: @escaping @Sendable () async -> String? = { nil }
    ) {
        self.transcriber = transcriber
        self.model = model
        self.tools = tools
        self.sensors = sensors
        self.status = status
        self.sound = sound
        self.tts = tts
        self.gate = gate
        self.approver = PanelApprover(status: status, timeout: approvalTimeout)
        self.frontmostBundleID = frontmostBundleID
        self.maxSteps = maxSteps
    }

    // MARK: - 热键配对入口

    /// ⌃⌥ 按下:开收音。
    public func start() async {
        approver.cancelPending()
        status.show(.dictating(partial: "🎙 说指令…"))
        sound.playStart()
        do {
            _ = try await transcriber.begin()
        } catch {
            status.show(.error("Agent 启动失败:\(error.localizedDescription)"))
            sound.playError()
        }
    }

    /// ⌃⌥ 松开:终稿 → 循环 → 播报。
    public func end() async {
        let transcript: String
        do {
            transcript = try await transcriber.endAndFinalize()
        } catch {
            status.show(.error("Agent 收音失败:\(error.localizedDescription)"))
            sound.playError()
            return
        }
        await run(transcript: transcript)
    }

    /// 全管道(VELA_AGENT_DEMO 调试入口/单测直入;跳过收音)。
    public func run(transcript: String) async {
        guard !isRunning else {
            Self.dbg("重入拒绝:上一会话仍在运行")
            status.show(.speaking(text: "上一条还在处理,先停了它"))
            status.show(.idle)
            return
        }
        isRunning = true
        defer { isRunning = false }
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            status.show(.speaking(text: "(没听到内容)"))
            sound.playError()
            status.show(.idle)
            return
        }

        let executor = GatedExecutor(inner: tools, gate: gate, approver: approver, frontmostBundleID: frontmostBundleID)
        let loop = AgentLoop(model: model, tools: executor, sensors: sensors, system: Self.systemPrompt, maxSteps: maxSteps)
        do {
            let outcome = try await loop.run(Conversation(items: [.user("用户说:「\(transcript)」")])) { [weak self] event in
                await self?.present(event)
            }
            await conclude(outcome)
        } catch let denied as GateDenied {
            Self.dbg("门控被拒/超时,取消整个任务")
            status.show(.speaking(text: "已取消:\(denied.reason)"))
            sound.playError()
            status.show(.idle)
        } catch is CancellationError {
            status.show(.idle)
        } catch {
            Self.dbg("大脑出错: \(error)")
            status.show(.error("大脑出错:\(error.localizedDescription)"))
            sound.playError()
            status.show(.idle)
        }
    }

    // MARK: - 循环事件 → 面板

    private func present(_ event: LoopEvent) {
        switch event {
        case .thinking(let step):
            Self.dbg("[步\(step)] 思考")
            status.show(.thinking)
        case .textDelta:
            break
        case .executing(let step, let call):
            status.show(.executing(label: "[\(step)/\(maxSteps)] \(call.name) \(call.argumentSummary)", awaitingApproval: false))
        case .toolFinished(let call, let result):
            Self.dbg("执行 \(call.name): \(result)")
        }
    }

    private func conclude(_ outcome: LoopOutcome) async {
        let say: String
        if outcome.hitStepLimit {
            say = outcome.finalText.isEmpty ? "已执行 \(maxSteps) 步,还没做完" : "已执行 \(maxSteps) 步:\(outcome.finalText)"
        } else {
            say = outcome.finalText.isEmpty ? "完成" : outcome.finalText
        }
        if outcome.lastToolOK { sound.playSuccess() } else { sound.playError() }
        status.show(.speaking(text: say))
        await tts.speak(say.replacingOccurrences(of: "\n", with: "。"))
        status.show(.idle)
    }

    static let systemPrompt = """
    你是 macOS 语音助手 Vela 的大脑。用户对着麦克风说了一句话,你通过调用工具操控电脑完成任务。
    规则:每轮只决定**下一个**动作(返回一个工具调用);工具结果会回喂给你;
    每轮末尾附有最新屏幕观察——先对照它确认上一步是否达到预期,再决定下一步;
    全部完成或无需工具时,直接用一句中文收口总结(不调用工具)。
    能一步完成就不要拆成多步。
    """

    static func dbg(_ message: String) {
        if ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" {
            FileHandle.standardError.write("[vela-agent] \(message)\n".data(using: .utf8)!)
        }
    }
}
