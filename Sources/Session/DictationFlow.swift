import Foundation
import Transcriber
import TextInjector
import StatusSurface
import Speaker
import UsageStats

/// 听写编排(spec §3.2 听写数据流;工单 I7)。
/// 热键按下 → 转写 begin(部分结果流)→ partial 增量上屏;
/// 松手 → endAndFinalize 出终稿 → 整体替换;异常进 .error 形态。
///
/// 增量策略:新 partial 以旧 partial 为前缀 → 只注入增量;否则整体替换
/// (SpeechAnalyzer 的易变段回退会产生非前缀 partial)。
@MainActor
public final class DictationFlow: SessionControlling {
    private let transcriber: any Transcribing
    private let injector: any TextInjecting
    private let status: any StatusPresenting
    private let sound: any FeedbackSounding
    private let stats: (any UsageStatsRecording)?

    private var partialTask: Task<Void, Never>?
    private var injectedText = ""
    /// finishDictation 已开始的标志:拦下取消后在途的 applyPartial,
    /// 防止其插到终稿同步之后(MainActor 无数据竞争,但 await 点可交错)
    private var isFinishing = false

    public init(
        transcriber: any Transcribing,
        injector: any TextInjecting,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        stats: (any UsageStatsRecording)? = nil
    ) {
        self.transcriber = transcriber
        self.injector = injector
        self.status = status
        self.sound = sound
        self.stats = stats
    }

    // MARK: - SessionControlling

    public func startDictation() async {
        partialTask?.cancel()
        injectedText = ""
        isFinishing = false
        status.show(.dictating(partial: ""))
        sound.playStart()
        injector.captureTarget()
        do {
            let stream = try await transcriber.begin()
            partialTask = Task { [weak self] in
                for await partial in stream {
                    await self?.applyPartial(partial.text)
                }
            }
        } catch {
            status.show(.error("听写启动失败:\(describe(error))"))
            sound.playError()
        }
    }

    public func finishDictation() async {
        isFinishing = true
        // 评审 F2:先 join 在途的 partial 消费(可能已过 isFinishing guard、
        // 正挂在 injector.await 上),否则终稿替换与迟到增量并发交错,屏上残留片段
        let inFlight = partialTask
        partialTask = nil
        inFlight?.cancel()
        await inFlight?.value
        do {
            let final = try await transcriber.endAndFinalize()
            Self.dbg("finish 终稿=\(final.count)字")
            await syncToText(final)
            status.show(.idle)
            sound.playSuccess()
            if !final.isEmpty { await stats?.record(dictationFinal: final) }
        } catch {
            Self.dbg("finish 抛错: \(error)")
            status.show(.error("终稿失败:\(describe(error))"))
            sound.playError()
        }
        injectedText = ""
    }

    // MARK: - 增量/替换

    private func applyPartial(_ text: String) async {
        guard !isFinishing else { return }
        status.show(.dictating(partial: text))
        await syncToText(text)
    }

    /// 把屏幕上的文字同步到 `text`:前缀延伸 → 注入增量;否则整体替换。
    private func syncToText(_ text: String) async {
        if text == injectedText { return }
        if text.hasPrefix(injectedText) {
            let delta = String(text.dropFirst(injectedText.count))
            let outcome = await injector.inject(delta)
            Self.dbg("inject 增量 \(delta.count)字 → \(outcome)")
            if case .failed(let reason) = outcome {
                status.show(.error("注入失败:\(reason)"))
                sound.playError()
            } else {
                injectedText = text
            }
        } else {
            let outcome = await injector.replaceSinceCapture(with: text)
            Self.dbg("replace 终稿 \(text.count)字 → \(outcome)")
            if case .failed(let reason) = outcome {
                status.show(.error("注入失败:\(reason)"))
                sound.playError()
            } else {
                injectedText = text
            }
        }
    }

    static func dbg(_ message: String) {
        if ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" {
            FileHandle.standardError.write("[vela-flow] \(message)\n".data(using: .utf8)!)
        }
    }

    private func describe(_ error: Error) -> String {
        error is LocalizedError ? (error as? LocalizedError)?.errorDescription ?? "\(error)" : "\(error)"
    }
}
