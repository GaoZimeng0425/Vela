import Foundation
import Transcriber
import StatusSurface
import Speaker
import Brain
import Tools
import GateKeeper

/// Agent 会话编排(spec §3.3;M2 正票:五态面板 + 门控 + TTS 播报)。
///
/// 流程:⌃⌥ 按下 → 收音 → 松开 → 终稿作为指令:
/// thinking(大脑决策)→ executing(门控裁决;confirm 则面板出放行按钮等 30s)
/// → executing(执行)→ speaking(TTS 念播报)→ idle。
/// 会话内门控放行记忆(ADR-0009):同类动作放过一次,本会话自动放行。
@MainActor
public final class AgentFlow {
    private let transcriber: any Transcribing
    private let brain: any Thinking
    private let tools: any ToolExecuting
    private let status: any StatusPresenting
    private let sound: any FeedbackSounding
    private let tts: any SpeechSynthesizing
    private let gate: any GateKeeping
    /// 上下文采集(截图+前台信息;组装层注入)
    private let contextProvider: @MainActor () async -> ContextPack
    /// 会话内放行记忆(松开热键/新会话 reset)
    private let sessionGate = SessionGate()
    /// 挂起的门控等待(空 = 没在等)
    private var gateBoxes: [GateContinuationBox] = []

    public init(
        transcriber: any Transcribing,
        brain: any Thinking,
        tools: any ToolExecuting,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        tts: any SpeechSynthesizing = NoopSpeechSynthesizer(),
        gate: any GateKeeping = RuleTableGateKeeper(),
        contextProvider: @escaping @MainActor () async -> ContextPack
    ) {
        self.transcriber = transcriber
        self.brain = brain
        self.tools = tools
        self.status = status
        self.sound = sound
        self.tts = tts
        self.gate = gate
        self.contextProvider = contextProvider
        status.onGateDecision = { [weak self] approved in
            Task { await self?.resolvePendingGate(approved: approved) }
        }
    }

    // MARK: - 热键配对入口

    /// ⌃⌥ 按下:开收音。
    public func start() async {
        sessionGate.reset()
        status.show(.dictating(partial: "🎙 说指令…"))
        sound.playStart()
        do {
            _ = try await transcriber.begin()
        } catch {
            status.show(.error("Agent 启动失败:\(error.localizedDescription)"))
            sound.playError()
        }
    }

    /// ⌃⌥ 松开:终稿 → 决策 → 执行 → 播报。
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
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            status.show(.speaking(text: "(没听到内容)"))
            sound.playError()
            status.show(.idle)
            return
        }
        status.show(.thinking)
        let context = await contextProvider()
        Self.dbg("上下文: app=\(context.frontmostApp) bundle=\(context.frontmostBundleID) 截图=\(context.screenshotJPEG?.count ?? 0)B")

        let decision: AgentDecision
        do {
            decision = try await brain.decide(transcript: transcript, context: context)
            Self.dbg("决策: say=\(decision.say) tool=\(decision.tool ?? "nil") args=\(decision.args)")
        } catch {
            Self.dbg("大脑出错: \(error)")
            status.show(.error("大脑出错:\(error.localizedDescription)"))
            sound.playError()
            status.show(.idle)
            return
        }

        var report = decision.say
        if let tool = decision.tool {
            let action = AgentAction(tool: tool, args: decision.args)
            // 门控裁决(ADR-0009:规则表优先;会话内同类已放行自动过)
            let verdict = gate.verdict(for: (tool, decision.args), frontmostBundleID: context.frontmostBundleID)
            if case .confirm(_, let reason) = verdict, !sessionGate.isGranted(verdict) {
                status.show(.executing(label: reason, awaitingApproval: true))
                Self.dbg("门控拦截 rule=\(verdict),等待放行…")
                let approved = await awaitGateDecision(timeoutSeconds: 30)
                guard approved else {
                    Self.dbg("门控被拒/超时,取消动作")
                    status.show(.speaking(text: "已取消:\(reason)"))
                    sound.playError()
                    status.show(.idle)
                    return
                }
                sessionGate.grant(verdict)
            }
            let argSummary = decision.args.values.sorted().joined(separator: " ")
            status.show(.executing(label: "\(tool) \(argSummary)", awaitingApproval: false))
            let result = await tools.execute(action)
            Self.dbg("执行: \(result)")
            report = result.ok
                ? "\(decision.say)(\(result.detail))"
                : "\(decision.say)\n⚠️ \(result.detail)"
            if result.ok { sound.playSuccess() } else { sound.playError() }
        } else {
            sound.playSuccess()
        }

        status.show(.speaking(text: report))
        await tts.speak(report)
        status.show(.idle)
    }

    // MARK: - 门控等待(面板放行/取消,或 30s 超时=取消)

    private func awaitGateDecision(timeoutSeconds: Double) async -> Bool {
        let box = GateContinuationBox()
        let result: Bool = await withCheckedContinuation { continuation in
            box.continuation = continuation
            gateBoxes.append(box)
            Task { [weak self, weak box] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                self?.timedOutGate(box)
            }
        }
        return result
    }

    private func timedOutGate(_ box: GateContinuationBox?) {
        guard let box, let index = gateBoxes.firstIndex(where: { $0 === box }) else { return }
        gateBoxes.remove(at: index)
        Self.dbg("门控 30s 超时,自动取消")
        box.fire(false)
    }

    private func resolvePendingGate(approved: Bool) async {
        // 放行/取消只对最早挂起的等待生效
        guard !gateBoxes.isEmpty else { return }
        let box = gateBoxes.removeFirst()
        Self.dbg("门控用户裁决: \(approved ? "放行" : "取消")")
        box.fire(approved)
    }

    static func dbg(_ message: String) {
        if ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" {
            FileHandle.standardError.write("[vela-agent] \(message)\n".data(using: .utf8)!)
        }
    }
}

/// 门控等待的续体盒子(隔离下 fire 恰好一次)。
@MainActor
final class GateContinuationBox {
    var continuation: CheckedContinuation<Bool, Never>?
    private var fired = false

    func fire(_ value: Bool) {
        guard !fired else { return }
        fired = true
        continuation?.resume(returning: value)
        continuation = nil
    }
}
