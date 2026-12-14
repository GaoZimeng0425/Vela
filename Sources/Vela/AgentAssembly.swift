import AgentCore
import EventCore
import Foundation
import Memory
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
    /// 程序写的记忆(任务档案、检查点存档);nil = 不写记忆(测试)
    private let archiver: MemoryArchiver?
    /// 跟着看板写任务档案的后台任务
    private var archiving: Task<Void, Never>?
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
        /// 对话窗口发文字前把焦点还给原来在用的应用;返回前台是否已不是 Vela
        var returnFocus: @MainActor () async -> Bool = { true }
        /// 启动多久还没接好就把攒着的话标「未处理」
        var startupTimeout: Duration = .seconds(30)
        /// 程序写的记忆(ADR-0024 4.9 第 2 条):任务结束写档案、检查点入账留存档;nil = 不写
        var archiver: MemoryArchiver?
    }

    init(_ parts: Parts) {
        hub = parts.hub
        board = parts.board
        main = parts.main
        tools = parts.tools
        workers = parts.workers
        approvals = parts.approvals
        journal = parts.journal
        archiver = parts.archiver
        bridge = TaskFeedBridge(feed: parts.feed)
        entries = InputEntries(hub: parts.hub, feed: parts.feed, returnFocus: parts.returnFocus)
        entries.expireHeld(after: parts.startupTimeout)
        pins = PointingPins(release: parts.releasePointing)
        // 翻记录查账:盘上整本账在后台读(主链上还在盘上的段),再并上内存里还没落盘的;按账序号去重
        tools.ledgerSearch = { [weak main = parts.main, journal = parts.journal] query in
            let whole = await Task.detached { journal?.readWholeLedger() }.value
            return Self.search([whole, main?.lastLog], for: query)
        }
        tools.userInputs = { [weak main = parts.main] in main?.turnUserInputs ?? [] }
        if let archiver = parts.archiver {
            // 检查点入账的同时留一份(写盘放后台,不卡主线程)
            parts.main.onCheckpointRecorded = { record in archiver.saveCheckpointLater(record) }
        }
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
    static func mainTools(routes: RouteTable, board: TaskLedger, memory: MemoryAccess? = nil) -> MainAgentTools {
        let kinds = BuiltinRoutes.taskRules.dispatchableKinds(in: routes).map { kind in
            (id: kind, summary: AgentProfile.worker(kind)?.summary ?? kind)
        }
        return MainAgentTools(kinds: kinds, board: board, port: nil, memory: memory)
    }

    /// 在主 Agent 的账上按字面找(翻记录):原样投影里的条目(append 起源),每条「#序号 原文」;
    /// 几份账按序号去重,取最近 10 条
    static func search(_ ledgers: [Conversation?], for query: String) -> [String] {
        var hits: [Int: String] = [:]
        for entry in ledgers.compactMap({ $0 }).flatMap(\.entries) {
            guard case .item(let item, .append) = entry.kind else { continue }
            let text: String
            switch item {
            case .user(let said): text = said
            case .assistant(let message): text = message.text
            case .toolResult(_, let name, let result): text = "\(name):\(result.detail)"
            case .observation: continue
            }
            guard text.localizedCaseInsensitiveContains(query) else { continue }
            hits[entry.seq] = "#\(entry.seq) " + String(text.prefix(200))
        }
        return hits.keys.sorted().suffix(10).compactMap { hits[$0] }
    }

    /// 等看板启动流程走完再按顺序接上(在后台任务里跑,不挡启动)
    func start(after boardStartup: Task<TaskBoardStartup.Outcome, Never>) async {
        let outcome = await boardStartup.value
        // 看板重放完:先跟上看板写任务档案(扫一遍已结束的卡补缺),再接干活 Agent——之后结束的卡一张不漏
        archiving = archiver?.follow(board)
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

    /// 应用退出前:等记忆的后台写做完,最多等 `timeout`(没接记忆直接返回)
    @discardableResult
    func waitForMemoryWrites(timeout: Duration = .seconds(2)) -> Bool {
        archiver?.waitForPendingWrites(timeout: timeout) ?? true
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
