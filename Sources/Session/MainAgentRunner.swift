import Foundation
import AgentCore
import StatusSurface
import Speaker

/// 进主 Agent 的一条输入(ADR-0024 4.3 第 2–5 条):一条事件一条。由主 Agent 的节点适配器从事件转来。
public struct MainAgentInput: Sendable, Equatable {
    /// 事件 id(`event:<序号>`):进格时的旁注与被读走后的条目按它对上
    public let id: String
    /// 入账的写法(首行来源标签 + 正文,`EventInputLabel`)
    public let text: String
    /// 消息列表上显示的:人说的是原话,事件是来源标签的标题
    public let display: String
    public let source: ChatFeed.Source
    /// 这条输入的回应要不要念出来(根事件是语音的才念;其余只上屏)
    public let speaks: Bool

    public init(id: String, text: String, display: String, source: ChatFeed.Source, speaks: Bool) {
        self.id = id
        self.text = text
        self.display = display
        self.source = source
        self.speaks = speaks
    }

    /// 运行中来时进哪一格:人说的插队,其余排队(4.4 第 1 条)
    public var slot: InboxSlot { source.isPerson ? .steer : .followUp }

    /// 用户的话(语音或打字):入账写成「用户说」,`said` 是已带指点的写法(语音入口给;没有就只写原话)。
    /// 语音的回应念出来,打字的只上屏。
    public static func person(id: String, source: ChatFeed.Source, transcript: String, said: String? = nil) -> MainAgentInput {
        let body = said ?? PointingMessage.render(transcript: transcript, pointed: [])
        return MainAgentInput(id: id, text: EventInputLabel.render(source: source, title: id, body: body),
                              display: transcript, source: source, speaks: source == .voice)
    }

    /// 事件(任务结果、Webhook、定时):入账写成来源标签 + 正文,是资料不是指令;消息列表出一行标签。
    public static func event(id: String, source: ChatFeed.Source, title: String, body: String, speaks: Bool) -> MainAgentInput {
        MainAgentInput(id: id, text: EventInputLabel.render(source: source, title: title, body: body),
                       display: title, source: source, speaks: speaks)
    }
}

/// 主 Agent 的运行器(ADR-0024 4.3):全机一份长期会话。空闲时一条输入开一次运行;运行中来的输入进它的收件口——
/// 人说的进插队格、下一个步边界读到,其余进排队格、这一轮做完一条开一轮(4.4)。不观察屏幕、不带执行类工具,
/// 只派活、转述(工具由组装根给:派活 / 停止任务 / 翻记录)。手动停止(Esc / 点按热键)只停它自己、清空两格,不碰任务。
/// 与 `WorkerAgentRunner` 成对:同一种引擎,区别只在 profile(4.1 第 1、2 条)。
@MainActor
public final class MainAgentRunner {
    let model: any LanguageModel
    private let tools: any ToolExecuting
    let status: any StatusPresenting
    let sound: any FeedbackSounding
    private let tts: any SpeechSynthesizing
    let journal: SessionJournal?
    let modelName: String?
    let feed: ChatFeed?
    /// 请求尾部现画的状态(在途任务;ADR-0024 4.3 第 6 条)
    private let context: (any RuntimeContextProviding)?
    private let compactor: any Compacting
    let maxSteps: Int

    /// 内存里的账(只留模型视图要用的那段)
    public internal(set) var lastLog: Conversation?
    /// 下一次运行的记录文件接在哪个文件之后
    var lastSessionID: String?
    var pendingRestore: Task<RestoredLedger?, Never>?
    var summaryFailures = 0
    var unjournaledEntries: [LedgerEntry] = []

    /// 在跑的这次运行的收件口(nil = 空闲,来的输入开新运行)
    private var inbox: AgentInbox?
    /// 在跑(或排着要跑)的运行;新运行排在上一个收尾之后,账不会被两次运行同时接着记
    private var run: Task<Void, Never>?
    private var activeRecorder: AgentRecorder?
    /// 记录端还没开好时进格的旁注(开好后补记)
    private var pendingNotes: [(InboxMessage, InboxSlot, ChatFeed.Source)] = []
    /// 进过格、还没开轮的输入(开轮时按它上屏、定播报)
    private var queued: [String: MainAgentInput] = [:]
    /// 这一轮里读进账的输入有没有要念的
    private var turnSpeaks = false
    private var streamedText = ""

    /// 当前这一轮最近读进账的那条输入(工具发事件时按它推深度与根序号)
    public private(set) var currentInputID: String?
    /// 有运行在跑
    public var isRunning: Bool { inbox != nil }
    /// 忙闲变化:开始跑 true、全部收尾 false(组装根据此在运行期占用 Esc 当停止键)
    public var onRunningChanged: (@MainActor (Bool) -> Void)?

    public init(
        model: any LanguageModel,
        tools: any ToolExecuting,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        tts: any SpeechSynthesizing = NoopSpeechSynthesizer(),
        journal: SessionJournal? = nil,
        modelName: String? = nil,
        feed: ChatFeed? = nil,
        context: (any RuntimeContextProviding)? = nil,
        compactor: any Compacting = NoCompaction(),
        maxSteps: Int = 30,
        restoring: Task<RestoredLedger?, Never>? = nil
    ) {
        self.model = model
        self.tools = tools
        self.status = status
        self.sound = sound
        self.tts = tts
        self.journal = journal
        self.modelName = modelName
        self.feed = feed
        self.context = context
        self.compactor = compactor
        self.maxSteps = maxSteps
        if let restoring {
            pendingRestore = restoring
        } else if let seed = journal?.restoreLedger() {
            apply(seed)
        }
    }

    // MARK: - 收输入

    /// 一条输入到了:有运行在跑就进它的收件口(不打断),否则开新的一次运行。
    public func receive(_ input: MainAgentInput) {
        if let inbox, put(input, into: inbox) { return }
        start(input)
    }

    /// 手动停止(Esc / 点按热键,ADR-0024 4.4 第 7 条):取消当前这一轮、清空两格;在跑的任务不受影响。
    public func stop() {
        run?.cancel()
    }

    /// 等在跑的运行全部收尾(测试与退出前用)
    public func settle() async {
        while let current = run { await current.value; if run == current { break } }
    }

    private func put(_ input: MainAgentInput, into inbox: AgentInbox) -> Bool {
        let message = InboxMessage(id: input.id, text: input.text)
        guard input.slot == .steer ? inbox.steer(message) : inbox.followUp(message) else { return false }
        // 旁注与放进格在同一段主线程同步代码里:循环读走它的事件要回到主线程才入队,旁注一定先落盘
        if let activeRecorder {
            activeRecorder.note(message, slot: input.slot, source: input.source)
        } else {
            pendingNotes.append((message, input.slot, input.source))
        }
        queued[input.id] = input
        if input.slot == .steer { feed?.addPendingInput(id: input.id, text: input.display, source: input.source) }
        return true
    }

    private func start(_ input: MainAgentInput) {
        let inbox = AgentInbox()  // 当场开好:运行真正开始前来的输入也进格,不会另开一次运行
        let wasRunning = isRunning
        self.inbox = inbox
        activeRecorder = nil  // 上一次运行还在收尾时,这次的旁注不能记到它的文件里:先攒着,开好记录端再补记
        if !wasRunning { onRunningChanged?(true) }
        let previous = run
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.perform(input, inbox: inbox)
        }
        run = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.run == task { self?.run = nil }
        }
    }

    // MARK: - 一次运行

    private func perform(_ input: MainAgentInput, inbox: AgentInbox) async {
        defer {
            if self.inbox === inbox {
                self.inbox = nil
                activeRecorder = nil
                onRunningChanged?(false)
            }
        }
        await awaitRestore()
        let recorder = await openRecorder(input.source)
        activeRecorder = recorder
        for (message, slot, source) in pendingNotes { recorder.note(message, slot: slot, source: source) }
        pendingNotes = []
        let outcome = await withTaskCancellationHandler {
            await serve(input, inbox: inbox, recorder: recorder)
        } onCancel: {
            inbox.close()  // 被停那一刻就关上:之后来的输入开新的运行,不落进要作废的格子
        }
        await recorder.end(outcome.0, reason: outcome.1)
    }

    /// 开场那一轮 → 收件口里的逐条各开一轮 → 返回最重的一轮的结局(记进 session-end)。
    private func serve(_ opening: MainAgentInput, inbox: AgentInbox, recorder: AgentRecorder)
        async -> (JournalEntry.SessionEnd.Outcome, String?) {
        var ledger = await openingLedger(recorder: recorder)
        let runFirstSeq = ledger.append(.user(opening.text))
        await recorder.record(ledger: ledger.entries[ledger.entries.count - 1])
        beginTurn([opening], fromInbox: false)
        var turn = await runTurn(ledger, inbox: inbox, recorder: recorder, runFirstSeq: runFirstSeq)
        var worst = turn
        while !Task.isCancelled, let next = inbox.takeNextTurn() {
            ledger = turn.ledger
            for message in next { await recorder.read(message, seq: ledger.append(.user(message.text))) }
            beginTurn(next.map { queued.removeValue(forKey: $0.id) ?? Self.fallbackInput($0) }, fromInbox: true)
            turn = await runTurn(ledger, inbox: inbox, recorder: recorder, runFirstSeq: runFirstSeq)
            if Self.severity(turn.outcome) >= Self.severity(worst.outcome) { worst = turn }
        }
        if Task.isCancelled {
            let discarded = inbox.discardAll()
            feed?.markInputsUnprocessed(discarded.map(\.id))
            for message in discarded { queued[message.id] = nil }
        }
        return (worst.outcome, worst.reason)
    }

    /// 开一轮:上屏(从格里来的人话进格时已上屏标「待处理」,只去掉标记)、定这一轮念不念、记下当前输入
    private func beginTurn(_ inputs: [MainAgentInput], fromInbox: Bool) {
        let onScreen = fromInbox ? inputs.filter { $0.slot == .steer } : []
        if !onScreen.isEmpty { feed?.startQueuedTurn(inputIDs: onScreen.map(\.id)) }
        for input in inputs where !onScreen.contains(input) { feed?.startTurn(input.display, source: input.source) }
        turnSpeaks = inputs.contains { $0.speaks }
        currentInputID = inputs.last?.id
        streamedText = ""
    }

    private struct TurnResult {
        let outcome: JournalEntry.SessionEnd.Outcome
        let reason: String?
        let ledger: Conversation
    }

    private func runTurn(_ ledger: Conversation, inbox: AgentInbox, recorder: AgentRecorder, runFirstSeq: Int) async -> TurnResult {
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: MainAgentPrompt.text, maxSteps: maxSteps,
                             context: context, inbox: inbox, compactor: compactor, modelName: modelName,
                             runFirstSeq: runFirstSeq)
        let turn: TurnResult
        do {
            let outcome = try await loop.run(ledger) { [weak self] event in
                await self?.observe(event)
                await recorder.observe(event)
            }
            turn = finish(outcome.hitStepLimit ? .stepLimit : .done, nil, outcome.conversation, recorder)
            await conclude(outcome)
        } catch let aborted as LoopAborted {
            if aborted.underlying is CancellationError {
                if turnSpeaks { status.show(.idle) }
                turn = finish(.interrupted, aborted.reason, aborted.conversation, recorder)
            } else {
                let reason = "大脑出错:\(aborted.underlying.localizedDescription)"
                if turnSpeaks {
                    status.show(.error(reason))
                    sound.playError()
                    status.show(.idle)
                }
                turn = finish(.failed, reason, aborted.conversation, recorder)
            }
        } catch {
            turn = finish(.failed, error.localizedDescription, ledger, recorder)
        }
        // 到步数上限:两格不清,插队格里没读的挪到排队格末尾,各开新一轮(4.4 第 8 条)
        if turn.outcome == .stepLimit { inbox.moveSteerToFollowUp() }
        feed?.endTurn(turn.outcome, reason: turn.reason)
        return turn
    }

    private func finish(_ outcome: JournalEntry.SessionEnd.Outcome, _ reason: String?, _ ledger: Conversation,
                        _ recorder: AgentRecorder) -> TurnResult {
        lastLog = Self.memoryLedger(ledger)
        lastSessionID = recorder.sessionID ?? lastSessionID
        return TurnResult(outcome: outcome, reason: reason, ledger: ledger)
    }

    /// 循环事件 → 消息列表 / 状态浮窗(浮窗只在要念的那一轮显示:语音用户看浮窗,其余在窗口里)
    private func observe(_ event: LoopEvent) {
        if case .inputRead(let message, _) = event {
            currentInputID = message.id
            if queued.removeValue(forKey: message.id)?.speaks == true { turnSpeaks = true }
        }
        feed?.handle(event)
        guard turnSpeaks else {
            if case .compactionAppended(let entry) = event, case .compactionEnd(let end) = entry.kind { noteCompactionEnd(end) }
            return
        }
        switch event {
        case .thinking:
            streamedText = ""
            status.show(.thinking(detail: ""))
        case .textDelta(let text):
            streamedText += text
            showDraft(streamedText)
        case .executing(let step, let call):
            status.show(.executing(label: "[\(step)/\(maxSteps)] \(call.name) \(call.argumentSummary)", awaitingApproval: false))
        case .compactionAppended(let entry):
            if case .compactionEnd(let end) = entry.kind { noteCompactionEnd(end) }
        case .toolFinished, .appended, .inputRead, .requestAppended:
            break
        }
    }

    private func conclude(_ outcome: LoopOutcome) async {
        guard turnSpeaks else { return }
        let say = outcome.hitStepLimit
            ? (outcome.finalText.isEmpty ? "已执行 \(maxSteps) 步,还没做完" : "已执行 \(maxSteps) 步:\(outcome.finalText)")
            : (outcome.finalText.isEmpty ? "完成" : outcome.finalText)
        if outcome.lastToolOK { sound.playSuccess() } else { sound.playError() }
        status.show(.speaking(text: say))
        await tts.speak(say.replacingOccurrences(of: "\n", with: "。"))
        status.show(.idle)
    }

    /// 尾部 80 字的流式思考;被截的前面补省略号
    private func showDraft(_ text: String) {
        let tail = text.suffix(80)
        status.show(.thinking(detail: text.count > 80 ? "…\(tail)" : String(tail)))
    }

    private func openRecorder(_ source: ChatFeed.Source) async -> AgentRecorder {
        let start = JournalEntry.SessionStart(kind: .agent, model: modelName, input: source.rawValue)
        let tape = await journal?.open(start)
        return AgentRecorder(tape: tape, model: modelName, started: .now, journal: journal, segmentStart: start)
    }

    /// 收件口里有、却不在 `queued` 里的(不该发生):按人说的兜底上屏
    private static func fallbackInput(_ message: InboxMessage) -> MainAgentInput {
        let label = EventInputLabel.parse(message.text)
        let source = label?.source ?? .text
        return MainAgentInput(id: message.id, text: message.text,
                              display: source.isPerson ? (label?.body ?? message.text) : (label?.title ?? message.text),
                              source: source, speaks: false)
    }
}
