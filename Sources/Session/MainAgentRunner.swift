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
    /// 说话时的选区按资料夹在后面(随机界符围栏,原文换行保留);选了却超过上限没带的,只记一句字数。
    /// 语音的回应念出来,打字的只上屏。
    /// `skillNote`:用户在这句话里用 `$名字` 点名的 skill 那一段(ADR-0030,`skillHeader` 起头),接在「用户说」之后;
    /// 只进账,消息列表与记笔记认的原话不带它。
    public static func person(id: String, source: ChatFeed.Source, transcript: String, said: String? = nil,
                              skillNote: String = "", selection: String = "",
                              omittedSelectionLength: Int = 0) -> MainAgentInput {
        var body = said ?? PointingMessage.render(transcript: transcript, pointed: [])
        if !skillNote.isEmpty { body += "\n" + skillNote }
        if !selection.isEmpty {
            body += "\n" + EventInputLabel.fenced(selection, header: selectionHeader)
        } else if omittedSelectionLength > 0 {
            body += "\n\(selectionHeader):选中了 \(omittedSelectionLength) 字,超过上限,没带上"
        }
        return MainAgentInput(id: id, text: EventInputLabel.render(source: source, title: id, body: body),
                              display: transcript, source: source, speaks: source == .voice)
    }

    /// 选区那一段的开头(消息列表回填时按它切掉,只显示原话)
    static let selectionHeader = "用户选中的文字"
    /// 点名 skill 那一段的开头(消息列表回填时同样按它切掉)
    public static let skillHeader = "用户指定的 skill"

    /// 事件(任务结果、Webhook、定时):入账写成来源标签 + 正文,是资料不是指令;消息列表出一行标签。
    public static func event(id: String, source: ChatFeed.Source, title: String, body: String, speaks: Bool) -> MainAgentInput {
        MainAgentInput(id: id, text: EventInputLabel.render(source: source, title: title, body: body),
                       display: title, source: source, speaks: speaks)
    }
}

/// 一轮里读进账的一条用户的话(语音或打字):账序号、输入 id、原话(不带指点、选区)
public struct TurnUserInput: Sendable, Equatable {
    public let ledgerSeq: Int
    public let inputID: String
    public let said: String

    public init(ledgerSeq: Int, inputID: String, said: String) {
        self.ledgerSeq = ledgerSeq
        self.inputID = inputID
        self.said = said
    }
}

/// 主 Agent 的运行器(ADR-0024 4.3):全机一份长期会话。空闲时一条输入开一次运行;运行中来的输入进它的收件口——
/// 人说的进插队格、下一个步边界读到,其余进排队格、这一轮做完一条开一轮(4.4)。不观察屏幕、不带执行类工具,
/// 只派活、转述(工具由组装根给:派活 / 停止任务 / 翻记录 / 记下来)。手动停止(Esc / 点按热键)只停它自己、清空两格,不碰任务。
/// 与 `WorkerAgentRunner` 成对:同一种引擎,区别只在 profile(4.1 第 1、2 条)。
///
/// 每次运行的收件口与它自己的记录端成对(`ActiveRun`):输入收下时在同一段同步代码里放进格、排旁注,
/// 开场那条也一样——记录端当场开好(发号、排开场行),不等落盘。收件口在最后一轮做完时当场关上,之后来的开新运行。
/// 运行与「重新开始」排在同一条链上依次做,账不会被两件事同时接着记。
@MainActor
public final class MainAgentRunner {
    let model: any LanguageModel
    let tools: any ToolExecuting
    let status: any StatusPresenting
    let sound: any FeedbackSounding
    private let tts: any SpeechSynthesizing
    let journal: SessionJournal?
    let modelName: String?
    let feed: ChatFeed?
    /// 请求尾部现画的状态(在途任务;ADR-0024 4.3 第 6 条)
    private let context: (any RuntimeContextProviding)?
    /// 请求尾部现画的记忆目录(ADR-0024 4.9 第 10 条),接在在途任务表之后;nil = 不带
    private let memoryCatalog: (any RuntimeContextProviding)?
    /// 系统提示词后面接的 skill 目录(ADR-0030):每轮开头现画一次,空串 = 不接。目录变了,系统提示词跟着变,
    /// 请求配置按「配置变了」重记一条(ADR-0024 4.8 第 9 条)。nil = 不带
    let skillCatalog: (any RuntimeContextProviding)?
    let compactor: any Compacting
    let maxSteps: Int
    /// 重试策略(ADR-0026 4.1):挂在「请求出错后」的挂钩问它
    let retryPolicy: RetryPolicy
    /// 事件实例(ADR-0028):主 Agent 一个,跨轮不重建;留状态的挂钩靠「运行开始」归零
    let events = LoopEvents()
    /// 会话记录的中转:记录端每场运行换一个,中转长住、最先注册(落盘要先于界面)
    let recorderRelay = AgentRecorder.Relay()

    /// 内存里的账(只留模型视图要用的那段)
    public internal(set) var lastLog: Conversation?
    /// 下一次运行的记录文件接在哪个文件之后
    var lastSessionID: String?
    var pendingRestore: Task<RestoredLedger?, Never>?
    var summaryFailures = 0
    var unjournaledEntries: [LedgerEntry] = []
    /// 上次进程留下、还没转述的事件类输入的 id(重启后由 hub 重投,组装根按它认出该接着转述的;取走即删)
    public internal(set) var unreadEventIDs: Set<String> = []
    /// 「重新开始」已占位、还没做完:这期间再点重新开始答「正在进行」
    var startOverPending = false
    /// 切回旧对话已占位、还没做完(同上)
    var resumePending = false
    /// /resume 候选按每本旧账记下(只读新出现或变了的本)
    let resumableCache = ResumableCache()
    /// 切回刚占好位(已排进运行链、还没开始做)时同步调一次(测试用的闸门,同 `onStartOverClaimed`)
    var onResumeClaimed: (@MainActor () -> Void)?
    /// 手动压缩已占位、还没做完:这期间再要压答「正在进行」;变了报 `onCompactingChanged`
    var compactPending = false { didSet { if compactPending != oldValue { onCompactingChanged?(compactPending) } } }
    /// `isCompacting` 变了(AgentCommands 据此重算 Esc 占不占)
    public var onCompactingChanged: (@MainActor (Bool) -> Void)?
    /// 在途的手动压缩(停止时取消它)
    var compactWork: Task<CompactOutcome, Never>?
    /// 手动压缩写盘期间先扣下的检查点:写盘成功才报给 `onCheckpointRecorded`(nil = 不扣,照常即报)
    var heldCheckpoints: [CheckpointRecord]?

    /// 一次运行:收件口与它自己的记录端成对
    final class ActiveRun {
        let inbox = AgentInbox()
        let recorder: AgentRecorder
        var task: Task<Void, Never>?
        init(recorder: AgentRecorder) { self.recorder = recorder }
    }

    /// 在跑的这次运行(nil = 空闲,来的输入开新运行)
    private var active: ActiveRun?
    /// 运行链的队尾:运行与「重新开始」依次做
    private var chainTail: Task<Void, Never>?
    /// 进过格、还没开轮的输入(开轮时按它上屏、定播报)
    private var queued: [String: MainAgentInput] = [:]
    /// 收下了、还没轮到的用户的话(进了格的,以及开新运行、还排在运行链上的开场那条):Esc 收下那一刻就占着
    private var waitingPersonInputIDs: Set<String> = []
    /// 当前这一轮在回应用户的话
    private var turnAnswersPerson = false
    /// 本进程收过的输入 id:同一条事件只转述一轮
    private var receivedIDs: Set<String> = []
    /// 这一轮读进账的输入(开轮那几条 + 轮中插队读到的)
    private var turnInputIDs: [String] = []
    /// 这一轮里读进账的输入有没有要念的
    private var turnSpeaks = false
    private var streamedText = ""

    /// 当前这一轮最近读进账的那条输入(工具发事件时按它推深度与根序号)
    public private(set) var currentInputID: String?
    /// 这一轮读进账的用户的话(语音或打字,按读进先后):记笔记时据此核对照抄、定出处(ADR-0024 4.9 第 2 条)
    public private(set) var turnUserInputs: [TurnUserInput] = []
    /// 这一轮开头的输入,按输入 id:循环入账时按它认是哪一条(序号由循环报)
    private var turnOpeners: [String: MainAgentInput] = [:]
    /// 有运行在跑
    public var isRunning: Bool { active != nil }
    /// 忙闲变化:开始跑 true、全部收尾 false(组装根据此在运行期占用 Esc 当停止键)
    public var onRunningChanged: (@MainActor (Bool) -> Void)?
    /// 输入那一轮结束(读进账的那一轮收尾,或被手动停止作废):组装根据此释放它的产出句柄
    public var onInputsSettled: (@MainActor ([String]) -> Void)?
    /// 检查点入账、已交给会话记录之后(ADR-0024 4.8 第 6 条、4.9 第 2 条):组装根据此留一份进记忆。
    /// 段 id 是检查点实际落进的那一段(压缩换段发生在留底那条,检查点落在新段)
    public var onCheckpointRecorded: (@MainActor (CheckpointRecord) -> Void)?
    /// 在回应用户的话:当前这一轮读进账的输入里有语音或打字,或收下了还没轮到的用户的话(收下那一刻就算)。
    /// 任务结果、Webhook、定时开的转述轮不算——
    /// 组装根只在这时占用 Esc 当停止键(ADR-0024 4.4)
    public private(set) var isAnsweringPerson = false
    /// `isAnsweringPerson` 变了
    public var onAnsweringPersonChanged: (@MainActor (Bool) -> Void)?
    /// 开过几次运行(看门狗据此判断停止之后还在跑的是不是同一次)
    public private(set) var startedRunCount = 0
    /// 最后一轮做完、收件口已关上、这次运行还没退出时等它(测试用的闸门:验证关上的收件口不再收输入)
    var afterLastTurn: (@MainActor () async -> Void)?
    /// 「重新开始」刚占好位(已排进运行链、还没开始做)时同步调一次(测试用的闸门:在这一刻送进输入,验证它排在重新开始后面)
    var onStartOverClaimed: (@MainActor () -> Void)?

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
        memoryCatalog: (any RuntimeContextProviding)? = nil,
        skillCatalog: (any RuntimeContextProviding)? = nil,
        compactor: any Compacting = NoCompaction(),
        maxSteps: Int = 30,
        retryPolicy: RetryPolicy = RetryPolicy(),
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
        self.memoryCatalog = memoryCatalog
        self.skillCatalog = skillCatalog
        self.compactor = compactor
        self.maxSteps = maxSteps
        self.retryPolicy = retryPolicy
        if let restoring {
            pendingRestore = restoring
        } else if let seed = journal?.restoreLedger() {
            apply(seed)
        }
        // 注册的先后就是收到的先后(ADR-0028 第 4 节):会话记录最先,然后是运行器自己的消息列表、浮窗与检查点,
        // 最后是挂在点上的——请求尾部的状态块与记忆目录、重试策略、收尾一问、空转识别、一步多调用的规则
        recorderRelay.register(on: events)
        registerObservations(on: events)
        events.on("主 Agent 运行器") { [weak self] (event: CompactionAppended) in await self?.reportCheckpoint(event) }
        if let context { TailHook("状态块", keeping: .perStep, context, on: events) }
        if let memoryCatalog { TailHook("记忆目录", keeping: .steady, memoryCatalog, on: events) }
        // 重试策略(ADR-0026 4.1)与收尾一问(第 6 节)。排在空转识别与调用规则之前:注册的先后就是收到的先后,
        // 空转识别先拦下同参数重复的调用,调用规则照着前面定下的走
        ModelRetryHook(policy: retryPolicy,
                       journal: { [weak self] record in await self?.recorderRelay.recorder?.retry(record) },
                       report: { [weak self] attempt in await self?.reportRetry(attempt) },
                       on: events)
        WrapUpPrompt(on: events)
        SpinDetection(events)
        CallRule(events)
    }

    // MARK: - 收输入

    /// 一条输入到了:有运行在跑就进它的收件口(不打断),否则开新的一次运行。放进格在返回前同步做完。
    /// 返回这条旁注的写盘任务(节点适配器等它写完再回 hub,hub 记「已取」时旁注已在文件里);
    /// 同一 id 只收一次(hub 重投不会叫醒两轮),重复的返回 nil。
    @discardableResult
    public func receive(_ input: MainAgentInput) -> Task<Void, Never>? {
        guard remember(input.id) else { return nil }
        if let active, let noted = put(input, into: active) { return noted }
        return start(input)
    }

    /// 记下收过的 id;已收过返回 false。按序号修剪:只留最近 `receivedIDLimit` 个序号以内的(hub 的重投不会隔那么远)
    func remember(_ id: String) -> Bool {
        guard receivedIDs.insert(id).inserted else { return false }
        if let seq = Self.seq(of: id), receivedIDs.count > Self.receivedIDLimit * 2 {
            receivedIDs = receivedIDs.filter { Self.seq(of: $0).map { $0 > seq - Self.receivedIDLimit } ?? true }
        }
        return true
    }

    static let receivedIDLimit = 1_000

    /// 输入 id(`event:<序号>`)里的序号(主 Agent 的节点适配器算重放起点也用它)
    public static func seq(of id: String) -> Int? {
        id.hasPrefix("event:") ? Int(id.dropFirst("event:".count)) : nil
    }

    /// 上次进程留下、还没转述的任务结果:是就认领(之后同一条不再认)
    public func claimUnreadEvent(_ id: String) -> Bool {
        unreadEventIDs.remove(id) != nil
    }

    /// 手动停止(Esc / 点按热键,ADR-0024 4.4 第 7 条):当场关上收件口、取消这次运行,在途的手动压缩也取消;在跑的任务不受影响。
    /// 当场关上:运行还在等装账或排在运行链上时按停止,之后来的话也开新的一轮,不落进要作废的格子
    public func stop() {
        active?.inbox.close()
        active?.task?.cancel()
        compactWork?.cancel()  // 在途的手动压缩一并取消(摘要请求随之取消,账不动)
    }

    /// 等运行链上的事全部做完(测试与退出前用)
    public func settle() async {
        while let current = chainTail { await current.value; if chainTail == current { break } }
    }

    private func put(_ input: MainAgentInput, into run: ActiveRun) -> Task<Void, Never>? {
        let message = InboxMessage(id: input.id, text: input.text)
        guard input.slot == .steer ? run.inbox.steer(message) : run.inbox.followUp(message) else { return nil }
        // 旁注与放进格在同一段主线程同步代码里:循环读走它的事件要回到主线程才入队,旁注一定先落盘
        let noted = run.recorder.note(message, slot: input.slot, source: input.source)
        queued[input.id] = input
        if input.source.isPerson { waitingPersonInputIDs.insert(input.id); refreshAnsweringPerson() }
        if input.slot == .steer { feed?.addPendingInput(id: input.id, text: input.display, source: input.source) }
        return noted
    }

    private func start(_ input: MainAgentInput) -> Task<Void, Never> {
        let wasRunning = isRunning
        let run = ActiveRun(recorder: .opening(.init(kind: .agent, model: modelName, input: input.source.rawValue),
                                               journal: journal, model: modelName))
        // 开场这条也排旁注:适配器等它落盘再回 hub,hub 记「已取」之后、开场条目入账之前退出,重启时它算没读
        let noted = run.recorder.note(InboxMessage(id: input.id, text: input.text), slot: input.slot, source: input.source)
        active = run
        if input.source.isPerson { waitingPersonInputIDs.insert(input.id); refreshAnsweringPerson() }
        // 用户的话收下即上屏(ADR-0024 4.7 第 8 条):与运行中插队同一条路,先标「待处理」,开轮时只去掉标记。
        // 开轮排在会话记录开场的两行写完之后,慢的时候(实测卡过 21 秒)别让界面像没收到
        if input.slot == .steer { feed?.addPendingInput(id: input.id, text: input.display, source: input.source) }
        startedRunCount += 1
        if !wasRunning { onRunningChanged?(true) }
        run.task = enqueue { [weak self] in await self?.perform(input, run: run) }
        return noted
    }

    /// 排进运行链:等前一件做完再做
    @discardableResult
    func enqueue<T: Sendable>(_ body: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = chainTail
        let work = Task { @MainActor in
            await previous?.value
            return await body()
        }
        let link = Task { @MainActor in _ = await work.value }
        chainTail = link
        Task { @MainActor [weak self] in
            await link.value
            if self?.chainTail == link { self?.chainTail = nil }
        }
        return work
    }

    // MARK: - 一次运行

    private func perform(_ input: MainAgentInput, run: ActiveRun) async {
        recorderRelay.begin(run.recorder)  // 这一场的记录端接上事件实例(会话记录最先收到)
        await awaitRestore()
        let outcome = await withTaskCancellationHandler {
            await serve(input, run: run)
        } onCancel: { [inbox = run.inbox] in
            inbox.close()  // 被停那一刻就关上:之后来的输入开新的运行,不落进要作废的格子
        }
        retire(run)
        await run.recorder.end(outcome.0, reason: outcome.1)
        recorderRelay.end()
    }

    /// 这次运行不再收输入:之后来的开新运行
    private func retire(_ run: ActiveRun) {
        guard active === run else { return }
        active = nil
        onRunningChanged?(false)
    }

    /// 开场那一轮 → 收件口里的逐条各开一轮 → 返回最重的一轮的结局(记进 session-end)。
    private func serve(_ opening: MainAgentInput, run: ActiveRun) async -> (JournalEntry.SessionEnd.Outcome, String?) {
        let recorder = run.recorder
        var ledger = await openingLedger(recorder: recorder)
        // 这一轮开头的输入由循环入账(ADR-0028 第 1 节第 11 条)。旁注行在循环入账那一下落(`openingAdmitted`):
        // 序号认循环报的,不在这里数——挂钩可以在前一条的紧后面追加条目,数出来的会错位。
        // 会话记录里行的先后不变:旁注行仍在这一轮其余各行之前
        let runFirstSeq = ledger.nextSeq
        beginTurn([opening])
        var turn = await runTurn(ledger, opening: [OpeningInput(id: opening.id, text: opening.text)], inbox: run.inbox,
                                 recorder: recorder, runFirstSeq: runFirstSeq)
        var worst = turn
        while !Task.isCancelled, let next = run.inbox.takeNextTurn() {
            ledger = turn.ledger
            beginTurn(next.map { queued.removeValue(forKey: $0.id) ?? Self.fallbackInput($0) })
            turn = await runTurn(ledger, opening: next.map { OpeningInput(id: $0.id, text: $0.text) }, inbox: run.inbox,
                                 recorder: recorder, runFirstSeq: runFirstSeq)
            if Self.severity(turn.outcome) >= Self.severity(worst.outcome) { worst = turn }
        }
        if Task.isCancelled {
            let discarded = run.inbox.discardAll()
            recorder.discard(discarded.map(\.id))
            feed?.markInputsUnprocessed(discarded.map(\.id))
            for message in discarded { queued[message.id] = nil; waitingPersonInputIDs.remove(message.id) }
            refreshAnsweringPerson()
            onInputsSettled?(discarded.map(\.id))
        } else {
            // 最后一轮做完,双保险:收件口在上面取空的那一下(`takeNextTurn` 返回 nil)已在同一把锁里关上,
            // 下面 retire 又在同一段同步代码里把 active 清掉——两道各自都挡得住,之后来的输入开新运行,不会落进没人读的格子
            if let afterLastTurn { await afterLastTurn() }
            retire(run)
        }
        return (worst.outcome, worst.reason)
    }

    /// 开一轮:上屏(用户的话收下时已上屏标「待处理」——插队的、开头的这句都是——只去掉标记;列表被清过的补一行;
    /// 其余在这时才上屏)、定这一轮念不念、记下当前输入。开头这几条的入账序号等循环入账时再来(`openingAdmitted`)
    private func beginTurn(_ inputs: [MainAgentInput]) {
        let onScreen = inputs.filter { $0.slot == .steer }
        // 重新开始、切回旧对话占位之后才来的话:收下时上过屏,随即被清屏清掉,开轮时补回来
        let lost = Set(feed?.startQueuedTurn(inputIDs: onScreen.map(\.id)) ?? [])
        for input in inputs where !onScreen.contains(input) || lost.contains(input.id) {
            feed?.startTurn(input.display, source: input.source)
        }
        turnSpeaks = inputs.contains { $0.speaks }
        for input in inputs { waitingPersonInputIDs.remove(input.id) }
        turnAnswersPerson = inputs.contains { $0.source.isPerson }
        refreshAnsweringPerson()
        turnInputIDs = inputs.map(\.id)
        turnUserInputs = []
        turnOpeners = Dictionary(inputs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        currentInputID = inputs.last?.id
        streamedText = ""
    }

    private struct TurnResult {
        let outcome: JournalEntry.SessionEnd.Outcome
        let reason: String?
        let ledger: Conversation
    }

    private func runTurn(_ ledger: Conversation, opening: [OpeningInput], inbox: AgentInbox, recorder: AgentRecorder,
                         runFirstSeq: Int) async -> TurnResult {
        let system = MainAgentPrompt.text + (await skillCatalog?.render() ?? "")
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: system, maxSteps: maxSteps,
                             inbox: inbox, compactor: compactor, modelName: modelName,
                             runFirstSeq: runFirstSeq, events: events)
        let turn: TurnResult
        do {
            let outcome = try await loop.run(ledger, opening: opening)
            // 结局映射(ADR-0026 4.2):输出被截断也算一个结局(消息列表的提示在 ChatFeed.endTurn);
            // 消息列表的「未处理」标记见下面的 catch 分支——只有按出错收尾的一轮才标
            let journalOutcome: JournalEntry.SessionEnd.Outcome =
                outcome.truncated ? .truncated : outcome.hitStepLimit ? .stepLimit : outcome.stuck ? .stuck : .done
            turn = finish(journalOutcome, nil, outcome.conversation, recorder)
            await conclude(outcome)
        } catch let aborted as LoopAborted {
            if aborted.underlying is CancellationError {
                if turnSpeaks { status.show(.idle) }
                turn = finish(.interrupted, aborted.reason, aborted.conversation, recorder)
            } else {
                // 一轮没回上(ADR-0026 4.4):这一轮读进账的用户的话标「未处理」,与崩溃前没读到的是同一个标记,
                // 不自动重跑,由用户重说;手动停止不在此列(上面的打断分支)
                feed?.markInputsUnprocessed(turnUserInputs.map(\.inputID))
                let reason = "大脑出错:\(aborted.underlying.localizedDescription)"
                if turnSpeaks {
                    status.show(.error(reason))
                    sound.playError()
                    status.show(.idle)
                }
                turn = finish(.failed, reason, aborted.conversation, recorder)
            }
        } catch {
            feed?.markInputsUnprocessed(turnUserInputs.map(\.inputID))
            turn = finish(.failed, error.localizedDescription, ledger, recorder)
        }
        // 到步数上限、原地打转提前收口:两格不清,插队格里没读的挪到排队格末尾,各开新一轮(4.4 第 8 条)
        if turn.outcome == .stepLimit || turn.outcome == .stuck { inbox.moveSteerToFollowUp() }
        feed?.endTurn(turn.outcome, reason: turn.reason)
        turnAnswersPerson = false
        refreshAnsweringPerson()
        onInputsSettled?(turnInputIDs)
        turnInputIDs = []
        return turn
    }

    private func finish(_ outcome: JournalEntry.SessionEnd.Outcome, _ reason: String?, _ ledger: Conversation,
                        _ recorder: AgentRecorder) -> TurnResult {
        lastLog = Self.memoryLedger(ledger)
        lastSessionID = recorder.sessionID ?? lastSessionID
        return TurnResult(outcome: outcome, reason: reason, ledger: ledger)
    }

    /// 往事件实例上注册运行器自己关心的播报(ADR-0028)。排在会话记录之后——落盘要先于界面。
    /// 消息列表 / 状态浮窗:浮窗只在要念的那一轮显示(语音用户看浮窗,其余在窗口里)
    private func registerObservations(on events: LoopEvents) {
        events.on("主 Agent 运行器") { [weak self] (event: InputDidArrive) -> AddedEntries in
            await self?.openingAdmitted(event)
            return .noOpinion
        }
        events.on("主 Agent 运行器") { [weak self] (event: InputRead) in await self?.noteRead(event) }
        events.on("主 Agent 运行器") { [weak self] (event: CompactionAppended) in await self?.compactionEnded(event) }
        events.on("主 Agent 运行器") { [weak self] (event: Thinking) in await self?.thought() }
        events.on("主 Agent 运行器") { [weak self] (event: TextDelta) in await self?.streamed(event) }
        events.on("主 Agent 运行器") { [weak self] (event: Executing) in await self?.executing(event) }
        events.on("主 Agent 运行器") { [weak self] (event: Appended) in await self?.feed?.handle(event) }
    }

    /// 读进一条插队:记下当前输入、这一轮读了谁的话(记笔记时据此核对照抄、定出处,ADR-0024 4.9 第 2 条)
    /// 一轮开头的输入入账了(由循环入账,ADR-0028):旁注行与这一轮用户的话的出处都认循环报的序号——
    /// 挂钩可以在前一条的紧后面追加条目,运行器事先数出来的会错位
    private func openingAdmitted(_ event: InputDidArrive) async {
        guard event.opening, let id = event.id, let input = turnOpeners[id] else { return }
        guard let recorder = recorderRelay.recorder else {
            DebugLog.write("开头的输入入账时没有记录端:\(id)")
            return
        }
        await recorder.read(InboxMessage(id: id, text: event.text), seq: event.seq)
        if input.source.isPerson {
            turnUserInputs.append(TurnUserInput(ledgerSeq: event.seq, inputID: id, said: input.display))
        }
    }

    private func noteRead(_ event: InputRead) {
        currentInputID = event.message.id
        turnInputIDs.append(event.message.id)
        let read = queued.removeValue(forKey: event.message.id)
        if let read, read.source.isPerson {
            turnUserInputs.append(TurnUserInput(ledgerSeq: event.seq, inputID: event.message.id, said: read.display))
        }
        if read?.speaks == true { turnSpeaks = true }
        waitingPersonInputIDs.remove(event.message.id)
        if read?.source.isPerson == true { turnAnswersPerson = true }
        refreshAnsweringPerson()
        feed?.handle(event)
    }

    private func compactionEnded(_ event: CompactionAppended) {
        if case .compactionEnd(let end) = event.entry.kind { noteCompactionEnd(end) }
    }

    private func thought() {
        feed?.handle(Thinking(step: 0))  // 消息列表只认「开新草稿位」,不看步数
        guard turnSpeaks else { return }
        streamedText = ""
        status.show(.thinking(detail: ""))
    }

    private func streamed(_ event: TextDelta) {
        feed?.handle(event)
        guard turnSpeaks else { return }
        streamedText += event.text
        showDraft(streamedText)
    }

    private func executing(_ event: Executing) {
        guard turnSpeaks else { return }
        status.show(.executing(label: "[\(event.step)/\(maxSteps)] \(event.call.name) \(event.call.argumentSummary)",
                               awaitingApproval: false))
    }

    /// 重试期间浮窗写明第几次重试(ADR-0026 4.1);只在要念的那一轮显示浮窗(照 `turnSpeaks` 的规矩)。
    /// 重试期间消息列表照常显示思考中:循环重发时会再发「思考中」,这里的话自然被换掉;重试用尽按出错收尾
    private func reportRetry(_ attempt: Int) {
        guard turnSpeaks else { return }
        status.show(.thinking(detail: ModelRetryHook.panelText(attempt: attempt)))
    }

    private func conclude(_ outcome: LoopOutcome) async {
        guard turnSpeaks else { return }
        let say = Self.spokenText(for: outcome, maxSteps: maxSteps)
        if outcome.lastToolOK { sound.playSuccess() } else { sound.playError() }
        status.show(.speaking(text: say))
        await tts.speak(say.replacingOccurrences(of: "\n", with: "。"))
        status.show(.idle)
    }

    /// 念出来 / 显示出来的那句话(ADR-0026 第 6 节):到墙与原地打转收了尾的(finalText 非空)就念收尾,
    /// 为空退回原来的文字;输出被截断的念已写的文字,没写出什么就说明被截断
    static func spokenText(for outcome: LoopOutcome, maxSteps: Int) -> String {
        if outcome.finalText.isEmpty {
            if outcome.truncated { return "输出被截断,先停下了" }
            if outcome.hitStepLimit { return "已执行 \(maxSteps) 步,还没做完" }
            if outcome.stuck { return "原地打转,先停下了" }
            return "完成"
        }
        return outcome.finalText
    }

    /// 这一轮在回应用户的话,或还有收下了、没轮到的用户的话
    private func refreshAnsweringPerson() {
        let answering = turnAnswersPerson || !waitingPersonInputIDs.isEmpty
        guard isAnsweringPerson != answering else { return }
        isAnsweringPerson = answering
        onAnsweringPersonChanged?(answering)
    }

    /// 没进主 Agent 就被丢弃的输入(上次进程留下、还待取的用户的话、Webhook、定时):消息列表上出一条「未处理」
    public func showDiscarded(_ input: MainAgentInput) {
        feed?.addDiscardedInput(text: input.display, source: input.source)
    }

    /// 尾部 80 字的流式思考;被截的前面补省略号
    private func showDraft(_ text: String) {
        let tail = text.suffix(80)
        status.show(.thinking(detail: text.count > 80 ? "…\(tail)" : String(tail)))
    }

    /// 收件口里有、却不在 `queued` 里的(不该发生):认得标签按标签;认不出的按资料(不当成用户的话)。
    /// 人的话要能从正文里取出原话(「用户说:「…」」)才算用户的话,取不出的同样按资料——记笔记只认原话
    static func fallbackInput(_ message: InboxMessage) -> MainAgentInput {
        let unknown = MainAgentInput(id: message.id, text: message.text, display: "资料(来源不明)", source: .webhook, speaks: false)
        guard let label = EventInputLabel.parse(message.text) else { return unknown }
        guard label.source.isPerson else {
            return MainAgentInput(id: message.id, text: message.text, display: label.title, source: label.source, speaks: false)
        }
        guard let said = ChatFeed.said(in: label.body) else { return unknown }
        return MainAgentInput(id: message.id, text: message.text, display: said, source: label.source, speaks: false)
    }
}
