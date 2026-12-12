import AgentCore
import EventCore
import Foundation
import Session
import TaskBoard

/// 两类 Agent 的组装(ADR-0024 第 6 节第 6 步):主 Agent、干活 Agent 池、放行中心、看板到消息列表的转交、两个入口。
/// 接线按 4.6 第 6 条的启动顺序:看板重放完 → 干活 Agent 的适配器接上 → 主 Agent 的适配器接上 → 入口开始收新事件。
@MainActor
final class AgentAssembly {
    let main: MainAgentRunner
    /// 放行挂任务卡(干活 Agent 共用一个)
    let approvals: TaskCardApprover
    let bridge: TaskFeedBridge
    let entries: InputEntries
    private let workers: [WorkerAgentRunner]
    private let tools: MainAgentTools
    private let hub: EventHub
    private let board: TaskLedger
    private let journal: SessionJournal?
    /// 指点钉住的元素什么时候放(ADR-0024 第 6 步:钉到下一句带指点的话或这件事做完)
    let pins: PointingPins
    private var settling: Task<Void, Never>?
    /// 看板重放完才知道启动界线,池子与主 Agent 的口在那之后建
    private(set) var pool: WorkerAgentPool?
    private var port: MainAgentPort?

    struct Parts {
        let hub: EventHub
        let board: TaskLedger
        let feed: ChatFeed
        let main: MainAgentRunner
        let tools: MainAgentTools
        let workers: [WorkerAgentRunner]
        let approvals: TaskCardApprover
        let journal: SessionJournal?
        let releasePointing: @MainActor () -> Void
    }

    init(_ parts: Parts) {
        hub = parts.hub
        board = parts.board
        main = parts.main
        tools = parts.tools
        workers = parts.workers
        approvals = parts.approvals
        journal = parts.journal
        bridge = TaskFeedBridge(feed: parts.feed)
        entries = InputEntries(hub: parts.hub, feed: parts.feed)
        pins = PointingPins(release: parts.releasePointing)
        tools.ledgerSearch = { [weak main = parts.main] query in Self.search(main?.lastLog, for: query) }
        entries.onDrained = { [weak self] in self?.settlePointing() }
        // 拼账不等看板:装好就回填消息列表,启动期攒着的话(标「待发送」)排在历史之后
        Task { @MainActor [main = parts.main] in await main.awaitRestore() }
    }

    /// 说出的一句话:钉住它带的指点,交给语音入口
    func utterance(_ captured: CapturedUtterance) {
        pins.hold(captured.pointedCount)
        entries.utterance(captured)
    }

    /// 主 Agent 闲下来、看板上没有在途任务、入口也没有还没交给 hub 的话:放掉指点钉住的元素
    func settlePointing() {
        pins.releaseIfSettled(mainRunning: main.isRunning, tasksInFlight: board.allCards.contains { !$0.column.isFinished },
                              entriesDrained: entries.isDrained)
    }

    /// 主 Agent 的工具(能派的活取自路由表里的干活 Agent,4.5 第 7 条)
    static func mainTools(routes: RouteTable, board: TaskLedger) -> MainAgentTools {
        let kinds = BuiltinRoutes.taskRules.dispatchableKinds(in: routes).map { kind in
            (id: kind, summary: AgentProfile.worker(kind)?.summary ?? kind)
        }
        return MainAgentTools(kinds: kinds, board: board, port: nil)
    }

    /// 在主 Agent 内存里那段账上按字面找(翻记录)
    static func search(_ ledger: Conversation?, for query: String) -> [String] {
        (ledger?.items ?? []).compactMap { item -> String? in
            let text: String
            switch item {
            case .user(let said): text = said
            case .assistant(let message): text = message.text
            case .toolResult(_, let name, let result): text = "\(name):\(result.detail)"
            case .observation: return nil
            }
            guard text.localizedCaseInsensitiveContains(query) else { return nil }
            return String(text.prefix(200))
        }.suffix(10)
    }

    /// 等看板启动流程走完再按顺序接上(在后台任务里跑,不挡启动)
    func start(after boardStartup: Task<TaskBoardStartup.Outcome, Never>) async {
        let outcome = await boardStartup.value
        let pool = WorkerAgentPool(runners: workers, startupBoundary: outcome.logBoundary)
        self.pool = pool
        for runner in workers { await hub.connect(WorkerAgentNode(id: runner.profile.id, pool: pool)) }
        // 主 Agent 先装好账(知道上次收下了却没转述的事件),再按它与「待取」的投递定从哪条起重放
        await main.awaitRestore()
        let (port, start) = await MainAgentPort.prepare(runner: main, hub: hub, boundary: outcome.logBoundary)
        self.port = port
        tools.attach(port)
        await hub.connect(MainAgentNode(port: port), start: start)
        bridge.start(board: board)
        let changes = board.cardChanges()
        settling = Task { @MainActor [weak self] in
            for await card in changes where card.column.isFinished { self?.settlePointing() }
        }
        entries.open()
    }

    /// 任务卡上的手动操作(放行、停止、读步骤全文)
    var taskActions: ChatTaskActions {
        ChatTaskActions(approvals: approvals, stop: { [weak self] taskID in self?.pool?.stopFromCard(taskID: taskID) },
                        stepDetail: { [journal] journalID, callID in
            // 读文件放到后台,不卡界面
            await Task.detached { try? journal?.taskRunStepResult(journalID, callID: callID)?.detail }.value
        })
    }
}

/// 语音、打字两个入口(ADR-0023 第 9 节第 1 条):说的话、打的字各发成一条事件进 EventHub,由路由表投给主 Agent。
/// 两类 Agent 都接上之前不收(启动顺序的最后一步):这期间来的先上屏标「待发送」攒着,开了按先后发出。
/// 发往 hub 的都排在同一条队尾上(打字前切回原应用也排在里面),前一句没收下,后一句不会先到。
@MainActor
final class InputEntries {
    private struct Outgoing {
        let event: SourceEvent
        let source: String
        /// 交给 hub 之前先做的(打字:把焦点还给原来在用的应用)
        let before: (@MainActor () async -> Void)?
    }

    private let hub: EventHub
    private let feed: ChatFeed?
    private var isOpen = false
    private var held: [Outgoing] = []
    private var tail: Task<Void, Never>?
    /// 排上队尾、hub 还没收下的条数
    private var inFlight = 0
    /// 攒着的和在途的都交完了(指点据此判断这句话是否已交给主 Agent)
    var onDrained: (@MainActor () -> Void)?

    init(hub: EventHub, feed: ChatFeed? = nil) {
        self.hub = hub
        self.feed = feed
    }

    /// 没有攒着的、也没有排着还没交给 hub 的
    var isDrained: Bool { held.isEmpty && inFlight == 0 }

    /// 按住 Agent 热键说的一句话 → input.utterance(选区单独一个字段)
    func utterance(_ captured: CapturedUtterance) {
        var body: [String: JSON] = ["transcript": .string(captured.transcript), "said": .string(captured.said)]
        if !captured.selection.isEmpty { body["selection"] = .string(captured.selection) }
        if captured.omittedSelectionLength > 0 { body["selectionOmitted"] = .number(Double(captured.omittedSelectionLength)) }
        send(Outgoing(event: SourceEvent(id: UUID().uuidString, type: "input.utterance",
                                         summary: String(captured.transcript.prefix(80)), body: .object(body)),
                      source: BuiltinRoutes.voiceEntry, before: nil),
             display: captured.transcript, as: .voice)
    }

    /// 对话窗口打的字 → input.typed;`before` 在轮到它、交给 hub 之前做
    func typed(_ text: String, before: (@MainActor () async -> Void)? = nil) {
        send(Outgoing(event: SourceEvent(id: UUID().uuidString, type: "input.typed", summary: String(text.prefix(80)),
                                         body: .object(["text": .string(text)])),
                      source: BuiltinRoutes.keyboardEntry, before: before),
             display: text, as: .text)
    }

    func open() {
        isOpen = true
        let pending = held
        held = []
        for outgoing in pending { enqueue(outgoing) }
        if pending.isEmpty { onDrained?() }
    }

    private func send(_ outgoing: Outgoing, display: String, as source: ChatFeed.Source) {
        guard isOpen else {
            held.append(outgoing)
            feed?.addUnsentInput(id: outgoing.event.id, text: display, source: source)
            return
        }
        enqueue(outgoing)
    }

    private func enqueue(_ outgoing: Outgoing) {
        let hub = hub
        let previous = tail
        inFlight += 1
        tail = Task { @MainActor [weak self] in
            await previous?.value
            await outgoing.before?()
            self?.feed?.removeUnsentInput(id: outgoing.event.id)
            await hub.receive(outgoing.event, from: outgoing.source)
            self?.delivered()
        }
    }

    private func delivered() {
        inFlight -= 1
        if isDrained { onDrained?() }
    }
}

/// 指点钉住的元素(ADR-0019)放多久:拆分后话交出去这一场就结束了,任务还要按 ref 操作那些元素,
/// 所以钉到下一句带指点的话(先放旧的再认新的)或这件事做完(主 Agent 闲下来、看板上没有在途任务)。
@MainActor
final class PointingPins {
    private let release: @MainActor () -> Void
    private var holding = false

    init(release: @escaping @MainActor () -> Void) {
        self.release = release
    }

    /// 新的一句要认指点之前:旧的先放掉(认新指点会钉上新的)
    func replaceBeforeNewPointing() {
        guard holding else { return }
        holding = false
        release()
    }

    /// 这句话带了指点:钉着
    func hold(_ pointedCount: Int) {
        if pointedCount > 0 { holding = true }
    }

    /// 这件事做完了才放:主 Agent 闲着、没有在途任务、入口里也没有还没交给主 Agent 的话(带指点的那句可能还在队尾上)
    func releaseIfSettled(mainRunning: Bool, tasksInFlight: Bool, entriesDrained: Bool) {
        guard holding, !mainRunning, !tasksInFlight, entriesDrained else { return }
        holding = false
        release()
    }
}
