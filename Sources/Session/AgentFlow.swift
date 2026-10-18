import Foundation
import Transcriber
import StatusSurface
import Speaker
import Brain
import Tools
import GateKeeper
import ScreenContext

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
    /// 多步上限(防大脑无限连环;到达即收口播报)
    private let maxSteps: Int
    /// 会话内放行记忆(松开热键/新会话 reset)
    private let sessionGate = SessionGate()
    /// 挂起的门控等待(空 = 没在等)
    private var gateBoxes: [GateContinuationBox] = []
    /// 会话运行标志(评审 I1:demo Task 与热键路由并发时,新会话先取消旧会话的门控等待)
    private var isRunning = false

    public init(
        transcriber: any Transcribing,
        brain: any Thinking,
        tools: any ToolExecuting,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        tts: any SpeechSynthesizing = NoopSpeechSynthesizer(),
        gate: any GateKeeping = RuleTableGateKeeper(),
        maxSteps: Int = 5,
        contextProvider: @escaping @MainActor () async -> ContextPack
    ) {
        self.transcriber = transcriber
        self.brain = brain
        self.tools = tools
        self.status = status
        self.sound = sound
        self.tts = tts
        self.gate = gate
        self.maxSteps = maxSteps
        self.contextProvider = contextProvider
        status.onGateDecision = { [weak self] approved in
            Task { await self?.resolvePendingGate(approved: approved) }
        }
    }

    // MARK: - 热键配对入口

    /// ⌃⌥ 按下:开收音。
    public func start() async {
        cancelPendingGates()  // 新会话:旧会话挂起的放行全部作废(评审 I1)
        isRunning = false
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
        // 评审 I1:重入守卫——上一会话还在跑(含挂起的门控等待)则先取消它
        cancelPendingGates()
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
        var turns: [AgentTurn] = []
        var finalSay = ""
        var lastOk = true

        loop: for step in 1...maxSteps {
            status.show(.thinking)
            let context = await contextProvider()
            Self.dbg("[步\(step)] 上下文: app=\(context.frontmostApp) bundle=\(context.frontmostBundleID) 截图=\(context.screenshotJPEG?.count ?? 0)B")

            let decision: AgentDecision
            do {
                decision = try await brain.decide(transcript: transcript, turns: turns, context: context)
                Self.dbg("[步\(step)] 决策: say=\(decision.say) tool=\(decision.tool ?? "nil") args=\(decision.args)")
            } catch {
                Self.dbg("[步\(step)] 大脑出错: \(error)")
                status.show(.error("大脑出错:\(error.localizedDescription)"))
                sound.playError()
                status.show(.idle)
                return
            }

            // tool == nil:任务收口
            guard let tool = decision.tool else {
                finalSay = decision.say
                break loop
            }

            // 门控裁决(ADR-0009:规则表优先;会话内同类已放行自动过)
            let verdict = gate.verdict(for: (tool, decision.args), frontmostBundleID: context.frontmostBundleID)
            if case .confirm(_, let reason) = verdict, !sessionGate.isGranted(verdict) {
                status.show(.executing(label: reason, awaitingApproval: true))
                Self.dbg("[步\(step)] 门控拦截 rule=\(verdict),等待放行…")
                let approved = await awaitGateDecision(timeoutSeconds: 30)
                guard approved else {
                    Self.dbg("[步\(step)] 门控被拒/超时,取消整个任务")
                    status.show(.speaking(text: "已取消:\(reason)"))
                    sound.playError()
                    status.show(.idle)
                    return
                }
                sessionGate.grant(verdict)
            }

            let argSummary = decision.args.values.sorted().joined(separator: " ")
            status.show(.executing(label: "[\(step)/\(maxSteps)] \(tool) \(argSummary)", awaitingApproval: false))
            let result = await tools.execute(AgentAction(tool: tool, args: decision.args))
            Self.dbg("[步\(step)] 执行: \(result)")
            lastOk = result.ok
            turns.append(.decision(decision))
            turns.append(.toolResult(tool: tool, ok: result.ok, detail: result.detail, callID: decision.callID))

            if step == maxSteps {
                // 步数用尽:不再问大脑,按现状收口(防止无限连环)
                Self.dbg("步数上限 \(maxSteps) 到达,强制收口")
                finalSay = "已执行 \(maxSteps) 步:\(decision.say)"
                break loop
            }
        }

        if lastOk { sound.playSuccess() } else { sound.playError() }
        status.show(.speaking(text: finalSay.isEmpty ? "完成" : finalSay))
        await tts.speak(finalSay.isEmpty ? "完成" : finalSay.replacingOccurrences(of: "\n", with: "。"))
        status.show(.idle)
    }

    // MARK: - 门控等待(面板放行/取消,或 30s 超时=取消)

    private func awaitGateDecision(timeoutSeconds: Double) async -> Bool {
        let box = GateContinuationBox()
        let result: Bool = await withCheckedContinuation { continuation in
            box.continuation = continuation
            gateBoxes.append(box)
            // 评审 I2:超时任务挂到 box 上,裁决先到则取消,不白挂 30s
            box.timeoutTask = Task { [weak self, weak box] in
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

    /// 新会话开始:作废所有挂起的门控等待(fire false,不执行)。
    private func cancelPendingGates() {
        guard !gateBoxes.isEmpty else { return }
        Self.dbg("新会话:作废 \(gateBoxes.count) 个挂起的放行等待")
        for box in gateBoxes { box.fire(false) }
        gateBoxes.removeAll()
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
    /// 30s 超时任务(fire 时取消,评审 I2)
    var timeoutTask: Task<Void, Never>?
    private var fired = false

    func fire(_ value: Bool) {
        guard !fired else { return }
        fired = true
        timeoutTask?.cancel()
        continuation?.resume(returning: value)
        continuation = nil
    }
}
