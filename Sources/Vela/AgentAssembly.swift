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
    /// 干活 Agent(/reload 会换,见 AgentAssembly+Reload)
    var workers: [WorkerAgentRunner]
    let tools: MainAgentTools
    let hub: EventHub
    let board: TaskLedger
    private let journal: SessionJournal?
    private let feed: ChatFeed
    /// 指点钉住的元素什么时候放(ADR-0024 第 6 步:钉到下一句带指点的话或这件事做完)
    let pins: PointingPins
    private var settling: Task<Void, Never>?
    /// 程序写的记忆(任务档案、检查点存档);nil = 不写记忆(测试)
    private let archiver: MemoryArchiver?
    /// 跟着看板写任务档案(同步观察看板)
    private var archiving: CardObservation?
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
        feed = parts.feed
        archiver = parts.archiver
        bridge = TaskFeedBridge(feed: parts.feed)
        entries = InputEntries(hub: parts.hub, feed: parts.feed)
        entries.expireHeld(after: parts.startupTimeout)
        pins = PointingPins(release: parts.releasePointing)
        // 翻记录查账:盘上的段在后台逐段扫(当前这本与「重新开始」归档的旧账,按时间范围),再并上内存里还没落盘的
        // (序号比盘上最大的还大的那些);这一轮被停止(Esc)就不再往下读
        tools.ledgerSearch = { [weak main = parts.main, journal = parts.journal] query, range in
            let pending = main?.lastLog
            let stop = StopFlag()
            let disk = await withTaskCancellationHandler {
                await Task.detached {
                    journal?.searchLedgers(query, in: range, skippingTools: [MainAgentTools.searchToolName],
                                           isCancelled: { stop.isSet })
                }.value
            } onCancel: {
                stop.set()
            }
            return Self.search(disk: disk, pending: pending, for: query, in: range, now: Date())
        }
        tools.userInputs = { [weak main = parts.main] in main?.turnUserInputs ?? [] }
        if let archiver = parts.archiver {
            // 检查点入账的同时留一份(写盘放后台,不卡主线程)
            parts.main.onCheckpointRecorded = { record in archiver.saveCheckpointLater(record) }
        }
        entries.onDrained { [weak self] in self?.settlePointing() }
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

    /// 主 Agent 的工具(能派的活取自路由表里的干活 Agent,4.5 第 7 条)。
    /// `profiles`:app 认得的全部干活 Agent,内建的加用户定义的(ADR-0016 第 1 条)——能派的类型按它对路由表,
    /// 一句话说明也从它取;默认只有内建的
    /// `skills`:skill 库(ADR-0030);给了才有 load_skill,主 Agent 的系统提示词与 `$名字` 点名也接它
    static func mainTools(routes: RouteTable, board: TaskLedger, skills: MainAgentSkills? = nil, memory: MemoryAccess? = nil,
                           profiles: [AgentProfile] = AgentProfile.builtinWorkers) -> MainAgentTools {
        let kinds = BuiltinRoutes.routeRules(for: .empty, workers: profiles.map(\.id)).dispatchableKinds(in: routes).map { kind in
            (id: kind, summary: profiles.first { $0.id == kind }?.summary ?? kind)
        }
        return MainAgentTools(kinds: kinds, board: board, port: nil, memory: memory, skills: skills)
    }

    /// 翻记录查账的结果行:盘上找到的,并上内存里当前这本账真正还没落盘的——序号比盘上最大的(`newestSeq`)还大的
    /// (没有时刻,算「现在」:时间范围到现在才算进来)。没接会话记录(`disk` 为 nil)时内存里的都算没落盘。
    /// 取最近 10 条,每条「#序号 日期 原文」,旧账的标「旧账 #序号」;盘上有段读不出时 `incomplete`
    static func search(disk: LedgerSearchResult?, pending: Conversation?, for query: String, in range: DateInterval,
                       now: Date) -> (rows: [String], incomplete: Bool) {
        var hits = disk?.hits ?? []
        if let pending, range.end.addingTimeInterval(1) >= now {
            // 已知局限:最新一段只有旧格式条目时 newestSeq 为空(旧格式不带账序号),内存里的旧格式条目全按「现在」并入、
            // 日期显示今天。只在升级后还没跑过新一轮时出现,跑过一轮最新一段就有新格式条目了;不为它另读旧格式
            let floor = disk?.newestSeq ?? 0
            for entry in pending.entries where entry.seq > floor {
                guard case .item(let item, .append) = entry.kind,
                      let text = SessionJournal.searchableText(item, skipping: [MainAgentTools.searchToolName]),
                      text.localizedCaseInsensitiveContains(query) else { continue }
                hits.append(LedgerHit(book: 0, seq: entry.seq, at: nil, text: text))
            }
        }
        let rows = hits.suffix(10).map { hit in
            (hit.book == 0 ? "" : "旧账 ") + "#\(hit.seq) " + MainAgentTools.day(hit.at ?? now) + " " + String(hit.text.prefix(200))
        }
        return (rows, disk?.incomplete ?? false)
    }

    /// 等看板启动流程走完再按顺序接上(在后台任务里跑,不挡启动)
    func start(after boardStartup: Task<TaskBoardStartup.Outcome, Never>) async {
        let outcome = await boardStartup.value
        // 看板重放完:先跟上看板写任务档案(扫一遍已结束的卡补缺),再接干活 Agent——之后结束的卡一张不漏
        archiving = archiver?.follow(board)
        let hub = self.hub
        let pool = WorkerAgentPool(runners: workers, startupBoundary: outcome.logBoundary, eventsUnderRoot: { root in
            (try? await hub.store?.events(rootSeq: root).events) ?? []
        })
        // 上次进程留下、没来得及跑的 Webhook / 定时直通事件:不自动跑,消息列表出来源标签标「未处理」
        pool.onDiscardedEntry = { [feed] event in
            feed.addDiscardedInput(text: EntryEventText.title(event), source: EntryEventText.source(of: event.type) ?? .webhook)
        }
        self.pool = pool
        // 逐个接时中途可能有 /reload 换了一批(接节点要等 hub):接之前核对它还在,去掉的不再接回来
        for id in workers.map(\.profile.id) where workers.contains(where: { $0.profile.id == id }) {
            await hub.connect(WorkerAgentNode(id: id, pool: pool))
        }
        // 主 Agent 先装好账(知道上次收下了却没转述的事件),再按它与「待取」的投递定从哪条起重放
        await main.awaitRestore()
        let (port, start) = await MainAgentPort.prepare(runner: main, hub: hub, boundary: outcome.logBoundary,
                                                        skills: tools.skills)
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
