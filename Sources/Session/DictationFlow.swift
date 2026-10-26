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
public final class DictationFlow: SessionMode {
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

    // MARK: - SessionMode

    /// 按下开听;松键出终稿替换。被抢占/打断时只关麦,不再注入(已上屏的部分结果保留)。
    /// 终稿段放进非结构化 Task:注入器的时序 sleep 在已取消任务里会变 no-op,
    /// 半途被取消的 ⌘V 可能贴进旧剪贴板——一旦开始就跑完。
    public func run(until release: ReleaseSignal) async {
        await startDictation()
        await release.wait()
        if Task.isCancelled {
            await abandon()
        } else {
            await Task { await self.finishDictation() }.value
        }
    }

    // MARK: - 阶段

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
        // 评审 F2:终稿替换前必须 join 在途的 partial 消费(可能已过 isFinishing guard、
        // 正挂在注入上),否则与迟到增量交错,屏上残留片段。
        // 不 cancel 它:注入器的时序 sleep 在已取消任务里会变 no-op(⌘V 可能贴进旧剪贴板)。
        // endAndFinalize 返回前会终止部分结果流 → 消费循环自然结束 → join 即可。
        let final: String
        do {
            final = try await transcriber.endAndFinalize().text
        } catch {
            Self.dbg("finish 抛错: \(error)")
            await stopPartials()
            status.show(.error("终稿失败:\(describe(error))"))
            sound.playError()
            injectedText = ""
            return
        }
        await joinPartials()
        Self.dbg("finish 终稿=\(final.count)字")
        await syncToText(final)
        status.show(.idle)
        sound.playSuccess()
        if !final.isEmpty { await stats?.record(dictationFinal: final) }
        injectedText = ""
    }

    /// 被打断:停止上屏,关掉转写会话(释放麦克风给下一个会话),丢弃终稿。
    private func abandon() async {
        isFinishing = true
        if (try? await transcriber.endAndFinalize()) != nil {
            await joinPartials()
        } else {
            await stopPartials()
        }
        injectedText = ""
        status.show(.idle)
    }

    /// 等部分结果消费循环自然结束(流已由 endAndFinalize 终止;在途注入做完)。
    private func joinPartials() async {
        let inFlight = partialTask
        partialTask = nil
        await inFlight?.value
    }

    /// 转写器异常、流可能没终止时的兜底:只能取消(之后不再注入任何东西)。
    private func stopPartials() async {
        let inFlight = partialTask
        partialTask = nil
        inFlight?.cancel()
        await inFlight?.value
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
