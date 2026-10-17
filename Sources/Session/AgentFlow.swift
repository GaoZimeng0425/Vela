import Foundation
import Transcriber
import StatusSurface
import Speaker
import Brain
import Tools

/// Agent 会话编排(M2 spike;spec §3.3 Agent 数据流的最小闭环)。
///
/// 流程:⌃⌥ 按下 → 收音(与听写共用转写器)→ 松开 → 终稿作为指令,
/// 连同上下文包交给大脑 → 决策 → 有工具就执行 → 面板播报。
/// 面板形态复用 M1 字幕胶囊(spike 不扩 StatusSurface API;思考/执行/播报三态 M2 正票补)。
@MainActor
public final class AgentFlow {
    private let transcriber: any Transcribing
    private let brain: any Thinking
    private let tools: any ToolExecuting
    private let status: any StatusPresenting
    private let sound: any FeedbackSounding
    /// 上下文采集(截图+前台信息;由组装层注入,Session 不依赖 AppKit 采集细节)
    private let contextProvider: @MainActor () async -> ContextPack

    public init(
        transcriber: any Transcribing,
        brain: any Thinking,
        tools: any ToolExecuting,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        contextProvider: @escaping @MainActor () async -> ContextPack
    ) {
        self.transcriber = transcriber
        self.brain = brain
        self.tools = tools
        self.status = status
        self.sound = sound
        self.contextProvider = contextProvider
    }

    static func dbg(_ message: String) {
        if ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" {
            FileHandle.standardError.write("[vela-agent] \(message)\n".data(using: .utf8)!)
        }
    }

    // MARK: - 热键配对入口

    /// ⌃⌥ 按下:开收音(面板进「说话」形态)。
    public func start() async {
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
            status.show(.dictating(partial: "(没听到内容)"))
            sound.playError()
            status.show(.idle)
            return
        }
        status.show(.dictating(partial: "🤔 思考中…"))
        let context = await contextProvider()
        Self.dbg("上下文: app=\(context.frontmostApp) 窗口=\(context.windowTitle) 截图=\(context.screenshotJPEG?.count ?? 0)B")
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
            status.show(.dictating(partial: "⚙️ \(tool)…"))
            let result = await tools.execute(AgentAction(tool: tool, args: decision.args))
            Self.dbg("执行: \(result)")
            report = result.ok ? "\(decision.say)(\(result.detail))" : "\(decision.say)\n⚠️ \(result.detail)"
            if result.ok { sound.playSuccess() } else { sound.playError() }
        } else {
            sound.playSuccess()
        }
        status.show(.dictating(partial: report))
        status.show(.idle)
    }
}
