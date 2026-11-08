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
///
/// 实时上屏只走 AX 直写;目标不支持(微信/Slack 等只能粘贴的应用)或中途写失败,
/// 本轮余下的部分结果只在胶囊里显示,松手后一次输入终稿——
/// 一轮听写最多动一次剪贴板,结构上消除连续粘贴与剪贴板还原的交错。
@MainActor
public final class DictationFlow: SessionMode {
    private let transcriber: any Transcribing
    private let injector: any TextInjecting
    private let status: any StatusPresenting
    private let sound: any FeedbackSounding
    private let stats: (any UsageStatsRecording)?
    /// 会话记录(ADR-0020;nil = 不记)
    private let journal: SessionJournal?

    private var partialTask: Task<Void, Never>?
    private var injectedText = ""
    /// finishDictation 已开始的标志:拦下取消后在途的 applyPartial,
    /// 防止其插到终稿同步之后(MainActor 无数据竞争,但 await 点可交错)
    private var isFinishing = false
    /// 本轮还在实时上屏;AX 写不进去时关掉,改为松手后一次输入
    private var isLive = true
    /// 本场记录写入端、松键时刻与按住时长(run(until:) 期间有值)
    private var tape: SessionTape?
    private var releasedAt: ContinuousClock.Instant?
    private var holdMs: Int?
    /// 本场结局(先失败者为准)
    private var outcome: (JournalEntry.SessionEnd.Outcome, String?) = (.done, nil)

    public init(
        transcriber: any Transcribing,
        injector: any TextInjecting,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        stats: (any UsageStatsRecording)? = nil,
        journal: SessionJournal? = nil
    ) {
        self.transcriber = transcriber
        self.injector = injector
        self.status = status
        self.sound = sound
        self.stats = stats
        self.journal = journal
    }

    // MARK: - SessionMode

    /// 按下开听;松键出终稿替换。被抢占/打断时只关麦,不再注入(已上屏的部分结果保留)。
    /// 终稿段放进非结构化 Task:注入器的时序 sleep 在已取消任务里会变 no-op,
    /// 半途被取消的 ⌘V 可能贴进旧剪贴板——一旦开始就跑完。
    public func run(until release: ReleaseSignal) async {
        let started = ContinuousClock.now
        outcome = (.done, nil)
        await startDictation()  // 先开麦,再写记录:记录的磁盘 I/O 不挡第一个字
        tape = await journal?.open(.init(kind: .dictation))
        await release.wait()
        releasedAt = .now
        holdMs = started.duration(to: .now).milliseconds
        if Task.isCancelled {
            await abandon()
            fail(.interrupted)
        } else {
            await Task { await self.finishDictation() }.value
        }
        let (result, reason) = outcome
        await tape?.record(.sessionEnd(.init(outcome: result, reason: reason, totalMs: started.duration(to: .now).milliseconds)))
        tape = nil
        releasedAt = nil
        holdMs = nil
    }

    /// 记下本场失败(已有失败则保留先到的)。
    private func fail(_ result: JournalEntry.SessionEnd.Outcome, _ reason: String? = nil) {
        guard outcome.0 == .done else { return }
        outcome = (result, reason)
    }

    // MARK: - 阶段

    public func startDictation() async {
        partialTask?.cancel()
        injectedText = ""
        isFinishing = false
        isLive = true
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
            fail(.failed, "启动失败:\(describe(error))")
        }
    }

    public func finishDictation() async {
        isFinishing = true
        // 评审 F2:终稿替换前必须 join 在途的 partial 消费(可能已过 isFinishing guard、
        // 正挂在注入上),否则与迟到增量交错,屏上残留片段。
        // 不 cancel 它:注入器的时序 sleep 在已取消任务里会变 no-op(⌘V 可能贴进旧剪贴板)。
        // endAndFinalize 返回前会终止部分结果流 → 消费循环自然结束 → join 即可。
        let transcript: FinalTranscript
        do {
            transcript = try await transcriber.endAndFinalize()
        } catch {
            Self.dbg("finish 抛错: \(error)")
            await stopPartials()
            status.show(.error("终稿失败:\(describe(error))"))
            sound.playError()
            injectedText = ""
            fail(.failed, "终稿失败:\(describe(error))")
            return
        }
        let final = transcript.text
        let finalizeMs = releasedAt.map { $0.duration(to: .now).milliseconds }
        await joinPartials()
        Self.dbg("finish 终稿=\(final.count)字")
        if final.isEmpty, injectedText.isEmpty { fail(.empty) }  // 没听到内容:没有要输入的,不记输入方式
        let (landed, route) = await syncToText(final)
        // 先出字再写记录(含录音落盘):记录的 I/O 不挡输入
        await recordUtterance(transcript, finalizeMs: finalizeMs)
        if outcome.0 != .empty { await tape?.record(.injection(.init(route: route, live: isLive, ok: landed))) }
        injectedText = ""
        guard landed else { return } // 失败形态留在胶囊上,不被 .idle 盖掉
        status.show(.idle)
        sound.playSuccess()
        if !final.isEmpty { await stats?.record(dictationFinal: final) }
    }

    /// 被打断:停止上屏,关掉转写会话(释放麦克风给下一个会话),丢弃终稿。
    private func abandon() async {
        isFinishing = true
        if let transcript = try? await transcriber.endAndFinalize() {
            await recordUtterance(transcript, finalizeMs: releasedAt.map { $0.duration(to: .now).milliseconds })  // 被打断也留下说了什么(不输入)
            await joinPartials()
        } else {
            await stopPartials()
        }
        injectedText = ""
        status.show(.idle)
    }

    private func recordUtterance(_ transcript: FinalTranscript, finalizeMs: Int?) async {
        await tape?.record(.utterance(.init(
            text: transcript.text, degraded: transcript.degraded, segments: transcript.segments,
            holdMs: holdMs, finalizeMs: finalizeMs)),
            audio: transcript.audio)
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
        guard isLive, text != injectedText else { return }
        let landed: Bool
        if text.hasPrefix(injectedText) {
            landed = await injector.injectLive(String(text.dropFirst(injectedText.count)))
        } else {
            landed = await injector.replaceLiveSinceCapture(with: text)
        }
        Self.dbg("live \(text.count)字 → \(landed)")
        if landed {
            injectedText = text
        } else {
            isLive = false // 屏上停在 injectedText,终稿时一次补齐
        }
    }

    /// 终稿:把屏幕上的文字同步到 `text`(完整回落链):前缀延伸 → 注入增量;否则整体替换。
    /// 返回 landed = false 表示没输入进去(已显示错误形态);route 记进会话记录。
    private func syncToText(_ text: String) async -> (landed: Bool, route: String) {
        if text == injectedText { return (true, "live") }
        // 实时上屏中途失败过:目标里的选区/光标可能已不在原处,终稿不接续增量,
        // 一律按账本整体替换(规划器会读实况选区)
        let canAppend = isLive || injectedText.isEmpty
        let outcome: InjectionOutcome
        if canAppend, text.hasPrefix(injectedText) {
            let delta = String(text.dropFirst(injectedText.count))
            outcome = await injector.inject(delta)
            Self.dbg("inject 增量 \(delta.count)字 → \(outcome)")
        } else {
            outcome = await injector.replaceSinceCapture(with: text)
            Self.dbg("replace 终稿 \(text.count)字 → \(outcome)")
        }
        switch outcome {
        case .injectedAX, .injectedAXUnverified:
            injectedText = text
            return (true, "ax")
        case .injectedPaste:
            injectedText = text
            return (true, "paste")
        case .injectedKeystroke:
            injectedText = text
            return (true, "keystroke")
        case .skippedSecureField:
            status.show(.error("密码输入框,不自动输入"))
            fail(.failed, "密码输入框")
            return (false, "secure")
        case .failed(let reason):
            status.show(.error("注入失败:\(reason)"))
            sound.playError()
            fail(.failed, reason)
            return (false, "failed")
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
