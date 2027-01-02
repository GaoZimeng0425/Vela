import AgentCore
import Foundation
import SessionCore
import Speaker
import StatusSurface
import Transcriber

/// 按住 Agent 热键说的一句话(ADR-0024 4.4 第 10 条):收音识别出的文字,连同说话时的选区与指点。
/// 交给语音入口发成一条 `input.utterance` 事件,进主 Agent(运行中就插队)。
/// 选区是外来的文字,单独一个字段进事件正文,由主 Agent 的输入按资料格式夹进账(`MainAgentInput.person`),不拼进「用户说」。
public struct CapturedUtterance: Sendable, Equatable {
    /// 识别出的原话
    public let transcript: String
    /// 「用户说」+ 指点的写法(不含选区)
    public let said: String
    /// 说话时焦点里选中的文字(改写类的活要用;空 = 没选或超过上限没带)
    public let selection: String
    /// 选中了却超过上限没带上的字数(0 = 没有这回事)
    public let omittedSelectionLength: Int
    /// 这句话带了几处指点(组装根据此决定指点钉住多久)
    public let pointedCount: Int
    /// 这句话指向里带 ref 的那些(认出元素的才记;ADR-0051:钉一批时据此记下所指的应用)
    public let pointedRefs: [String]
    /// 这句话的指点属于哪一批:钉住的元素按批移交、按批放(ADR-0019;nil = 这句没走指点批)
    public let pointedOwner: UInt64?

    public init(transcript: String, said: String, selection: String, omittedSelectionLength: Int = 0,
                pointedCount: Int, pointedRefs: [String] = [], pointedOwner: UInt64? = nil) {
        self.transcript = transcript
        self.said = said
        self.selection = selection
        self.omittedSelectionLength = omittedSelectionLength
        self.pointedCount = pointedCount
        self.pointedRefs = pointedRefs
        self.pointedOwner = pointedOwner
    }
}

/// 语音入口的前一段(ADR-0024 4.4 第 10 条):按住热键只管收音识别,说出的话交出去就结束这一场——
/// 不再在这一场里跑 Agent 循环,所以按下热键、听写、对话窗口的语音按钮都不会取消主 Agent 的运行。
/// 谁占麦克风照旧由会话协调器仲裁(两段收音不能同时占着转写器)。
/// 与 `DictationFlow` 成对:同样是按住收音,听写把字打进前台应用,这里把话交给主 Agent。
@MainActor
public final class UtteranceCapture: SessionMode {
    /// 选区超过它就不带(改写类的活不处理整篇文档)
    public static let selectionLimit = 4000

    private let transcriber: any Transcribing
    private let status: any StatusPresenting
    private let sound: any FeedbackSounding
    /// 会话核心(原话与录音记进会话记录;nil = 不记)
    private let sessions: AgentSessions?
    private let selectedText: @Sendable () async -> String
    /// 每场收音领一个新批号(组装根接 `PointingPins.nextOwner()`):指点跟着「这条正在组织的输入」走,
    /// 第二场不会放掉第一场交出去的钉
    private let nextOwner: @MainActor () -> UInt64
    /// 收音期间的指点(ADR-0019 P2;nil = 这一段没有指点,比如测试)
    private let pointing: (any PointingCollecting)?
    private let onUtterance: @MainActor (CapturedUtterance) -> Void

    public init(transcriber: any Transcribing, status: any StatusPresenting, sound: any FeedbackSounding = NoopSoundFeedback(),
                sessions: AgentSessions? = nil, selectedText: @escaping @Sendable () async -> String = { "" },
                nextOwner: @escaping @MainActor () -> UInt64 = { 0 },
                pointing: (any PointingCollecting)? = nil,
                onUtterance: @escaping @MainActor (CapturedUtterance) -> Void) {
        self.transcriber = transcriber
        self.status = status
        self.sound = sound
        self.sessions = sessions
        self.selectedText = selectedText
        self.nextOwner = nextOwner
        self.pointing = pointing
        self.onUtterance = onUtterance
    }

    /// 按下开收音 → 松键出终稿 → 交出这句话。被抢占 / 打断:关麦,不交。
    public func run(until release: ReleaseSignal) async {
        let started = ContinuousClock.now
        status.show(.dictating(partial: ""))
        sound.playStart()
        let stream: AsyncStream<PartialTranscript>
        do {
            stream = try await transcriber.begin()
        } catch {
            status.show(.error("收音启动失败:\(error.localizedDescription)"))
            sound.playError()
            return
        }
        let partials = Task { [status] in
            for await partial in stream where !partial.text.isEmpty { status.show(.dictating(partial: partial.text)) }
        }
        // 每场收音领一个新的批号,收音开始才开批(浮窗这时已选好屏,工具栏跟得上它);
        // 这一场攒下的指点随这句话一起交出去
        let owner = nextOwner()
        await pointing?.begin(.voice(owner: owner))
        await release.wait()
        let released = ContinuousClock.now
        // 作废的那一场(Esc / 点按 / 被抢占):指点只卸不收
        let abandoned = Task.isCancelled || release.isAbandoned
        let finishing = abandoned ? nil : pointing.map { collector in Task { await collector.finish(owner: owner) } }
        if abandoned { await pointing?.cancel(owner: owner) }
        let final: FinalTranscript
        do {
            final = try await transcriber.endAndFinalize() // 取消也要关麦,释放给下一个会话
            await partials.value
        } catch {
            partials.cancel()
            _ = await finishing?.value
            await settle(owner: owner, handedOver: false)
            status.show(.error("收音失败:\(error.localizedDescription)"))
            sound.playError()
            return
        }
        let holdMs = started.duration(to: released).milliseconds
        let finalizeMs = released.duration(to: .now).milliseconds
        // 先交出这句话再写盘:写记录慢不拖住主 Agent 读到它
        if !Task.isCancelled, !release.isAbandoned {
            let timing = final.startedAt.flatMap { start in final.segments.map { SpeechTiming(segments: $0, startedAt: start) } }
            await hand(over: final.text, pointed: await finishing?.value ?? [], pointedOwner: owner, timing: timing)
        } else {
            // 松手之后才被打断的:指点收完了,只是这句不交——钉住的元素放掉
            _ = await finishing?.value
            await settle(owner: owner, handedOver: false)
            status.show(.idle)
        }
        await record(final, holdMs: holdMs, finalizeMs: finalizeMs)
    }

    /// 跳过收音直接交一句话(VELA_AGENT_DEMO 调试入口;可带指点,带时要说明指点属于哪一批)
    public func submit(transcript: String, pointed: [PointingInput] = [], pointedOwner: UInt64? = nil) async {
        await hand(over: transcript, pointed: pointed, pointedOwner: pointedOwner)
    }

    private func hand(over transcript: String, pointed: [PointingInput], pointedOwner: UInt64?,
                      timing: SpeechTiming? = nil) async {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            status.show(.speaking(text: "(没听到内容)"))
            sound.playError()
            status.show(.idle)
            await settle(owner: pointedOwner, handedOver: false) // 指了却没说出话:钉住的元素放掉
            return
        }
        let selection = await selectedText()
        // 取选区要等一会儿:这期间被打断(Esc / 点按)就不交
        guard !Task.isCancelled else {
            status.show(.idle)
            await settle(owner: pointedOwner, handedOver: false)
            return
        }
        let fits = selection.count <= Self.selectionLimit
        status.showHeard(text) // 松手后原话常驻浮窗顶部
        let said = PointingMessage.render(transcript: text, pointed: pointed, timing: timing)
        onUtterance(CapturedUtterance(transcript: text, said: said,
                                      selection: fits ? selection : "", omittedSelectionLength: fits ? 0 : selection.count,
                                      pointedCount: pointed.count, pointedRefs: pointed.flatMap(\.refs),
                                      pointedOwner: pointedOwner))
        await settle(owner: pointedOwner, handedOver: true)
        status.show(.idle) // 收音这一路说完了:浮窗交回主 Agent(它在跑就接着显示它的)
    }

    /// 没走指点批的话(nil)没什么可移交或放掉的
    private func settle(owner: UInt64?, handedOver: Bool) async {
        guard let owner else { return }
        await pointing?.settle(owner: owner, handedOver: handedOver)
    }

    /// 原话与录音记进会话记录(一句话一场会话;不是主 Agent 的对话)。载荷的形状与转换器给旧数据写的一致
    private func record(_ final: FinalTranscript, holdMs: Int, finalizeMs: Int) async {
        guard let sessions else { return }
        let session: SessionLog
        do {
            session = try sessions.create(kind: AgentSessions.dialogueKind)
        } catch {
            DebugLog.write("按住说话的那句没记进会话(会话建不出来):\(error)")
            return
        }
        var said = JournalEntry.Utterance(text: final.text, degraded: final.degraded, segments: final.segments,
                                          holdMs: holdMs, finalizeMs: finalizeMs)
        if let audio = final.audio { said.audio = sessions.saveAudio(audio, session: session) }
        if let payload = try? JSONDecoder().decode(SessionCore.JSONValue.self, from: JSONEncoder().encode(said)) {
            do {
                try session.append(.plugin(PluginRecord(type: VelaRecordType.utterance.rawValue, data: payload)))
            } catch {
                DebugLog.write("按住说话的那句没记进会话:\(error)")
            }
        }
        await sessions.retire(session)
    }
}
