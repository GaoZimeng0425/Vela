import AgentCore
import EventCore
import Foundation
import MCPServer
import Memory
import os
import ScreenContext
import Session
import TaskBoard

/// 组装根给任务池与主 Agent 工具的补发口:产出方自己交不了时,以 app 的名义在 `parent` 后面补一条任务失败
typealias AppFailureReissue = @Sendable (_ event: SourceEvent, _ parent: SubscriberEvent) async -> SubscriberEvent?

/// 两类 Agent 的组装(ADR-0024 第 6 节第 6 步):主 Agent、干活 Agent 池、放行中心、看板到消息列表的转交、两个入口。
/// 接线按 4.6 第 6 条的启动顺序:看板重放完 → 干活 Agent 的适配器接上 → 主 Agent 的适配器接上 → 入口开始收新事件。
@MainActor
final class AgentAssembly {
    let main: MainAgentRunner
    /// 放行挂任务卡(干活 Agent 共用一个)
    let approvals: TaskCardApprover
    /// 问用户的卡(ADR-0063):主 Agent 拿不准时盖住输入卡片
    let questions: QuestionCenter
    let bridge: TaskFeedBridge
    /// 旧任务的步骤从会话记录里补内容:Mac 的卡与手机的卡共用这一份
    let backfill: TaskStepBackfill
    let entries: InputEntries
    /// 干活 Agent(/reload 会换,见 AgentAssembly+Reload)
    var workers: [any WorkerRunning]
    /// 配置里已经去掉、还有任务没结束而先留着的:不再派新活
    var retiredKinds: Set<String> = []
    let tools: MainAgentTools
    let hub: EventHub
    let board: TaskLedger
    private let sessions: AgentSessions
    /// MCP 这一路的接线:问题路由到主 Agent、任务收尾取事实交给池子(ADR-0018)
    private let mcp: MCPMounting?
    private let plugins: PluginMounting?
    /// 主 Agent 侧系统插话的节流(窗口、成功才记的规矩见 `SteerThrottle`)
    private var steerThrottle = SteerThrottle()
    private let feed: ChatFeed
    /// 指点钉住的元素什么时候放(ADR-0024 第 6 步:钉到下一句带指点的话或这件事做完)
    let pins: PointingPins
    /// 指点截图的槽清空(ADR-0019 P3,与钉住的元素同一套收尾口径;nil = 没接)
    private let clearScreenshots: (@MainActor () -> Void)?
    private var settling: Task<Void, Never>?
    /// 程序写的记忆(任务档案、检查点存档);nil = 不写记忆(测试)
    private let archiver: MemoryArchiver?
    /// 防睡保跑(ADR-0017 第 5 条前半句)的断言持有者;nil = 不持(测试)
    private let power: PowerAssertionKeeper?
    /// 跟着看板写任务档案(同步观察看板)
    private var archiving: CardObservation?
    /// 待办交接的协调器与它的观察(ADR-0056)
    private let todoHandoff: TodoHandoffCoordinator?
    private var todoFollowing: CardObservation?
    /// 看板重放完才知道启动界线,池子与主 Agent 的口在那之后建
    private(set) var pool: WorkerAgentPool?
    private var port: MainAgentPort?
    /// 启动恢复:旧记录转换的报告上了屏、主 Agent 接回上一场对话之后做完(见 `start`)
    let recovered: Task<Void, Never>

    struct Parts {
        let hub: EventHub
        let board: TaskLedger
        let feed: ChatFeed
        let main: MainAgentRunner
        let tools: MainAgentTools
        let workers: [any WorkerRunning]
        let approvals: TaskCardApprover
        /// 问人中心(ADR-0063);不给就自己建一个没接线的(测试)
        var questions: QuestionCenter?
        let sessions: AgentSessions
        /// MCP 这一路的接线(ADR-0018):任务收尾取这段时间的问题带进结果;nil = 不接(测试)
        var mcp: MCPMounting?
        /// 插件的接线(ADR-0045):干活 Agent 的发事件工具、插件节点;nil = 不接(测试)
        var plugins: PluginMounting?
        /// 首次启动把旧记录转成事件日志(ADR-0033 第 6 节):在主 Agent 接回上一场对话之前做完,交回要在对话窗口里
        /// 各占一行的报告(没有旧记录、或转过一次了就是空)。nil = 不转(测试)
        var upgrade: Task<[String], Never>?
        /// 放掉某一批指点钉住的元素(按归属;ADR-0019)
        let releasePointing: @MainActor (UInt64) -> Void
        /// 这一批指向的应用(ADR-0051):`PointingPins` 钉一批时写,组装根把它接到 `ActionTarget` 上读
        var pointedApp: PointedAppBox = PointedAppBox()
        /// 按 ref 查所指元素属主的应用(查不到 = nil;组装根从 ref 表接)
        var appOfRef: @MainActor (String) -> FrontmostApp? = { _ in nil }
        /// 指点截图的槽(ADR-0019 P3):全部收尾时清一次——这句话没引发任何观察的话,图不留给以后不相干的任务。
        /// nil = 没接(测试)
        var clearScreenshots: (@MainActor () -> Void)?
        /// 启动多久还没接好就把攒着的话标「未处理」
        var startupTimeout: Duration = .seconds(30)
        /// 程序写的记忆(ADR-0024 4.9 第 2 条):任务结束写档案、检查点入账留存档;nil = 不写
        var archiver: MemoryArchiver?
        /// 防睡保跑(ADR-0017 第 5 条前半句):有在跑的事持「阻止空闲睡眠」断言;nil = 不持(测试)
        var power: PowerAssertionKeeper?
        /// 待办交接的协调器(ADR-0056):任务完成 / 失败 / 停止 → 待办自动勾掉或标「没办成」;nil = 不接(测试)
        var todoHandoff: TodoHandoffCoordinator?
    }

    init(_ parts: Parts) {
        hub = parts.hub
        board = parts.board
        main = parts.main
        tools = parts.tools
        workers = parts.workers
        approvals = parts.approvals
        questions = parts.questions ?? QuestionCenter()
        sessions = parts.sessions
        mcp = parts.mcp
        plugins = parts.plugins
        feed = parts.feed
        archiver = parts.archiver
        todoHandoff = parts.todoHandoff
        clearScreenshots = parts.clearScreenshots
        power = parts.power
        backfill = TaskStepBackfill { [sessions = parts.sessions] in await sessions.taskStepFills(sessionID: $0) }
        bridge = TaskFeedBridge(feed: parts.feed, backfill: backfill)
        entries = InputEntries(hub: parts.hub, feed: parts.feed)
        entries.expireHeld(after: parts.startupTimeout)
        pins = PointingPins(release: parts.releasePointing, appOfRef: parts.appOfRef, pointedApp: parts.pointedApp)
        tools.userInputs = { [weak main = parts.main] in main?.turnUserInputs ?? [] }
        if let archiver = parts.archiver {
            // 检查点入账的同时留一份(写盘放后台,不卡主线程)
            parts.main.onCheckpointRecorded = { record in archiver.saveCheckpointLater(record) }
        }
        // 启动恢复不等看板:旧记录转完就把上一场对话接回来、消息列表回填,启动期攒着的话(标「待发送」)排在历史之后
        let upgrade = parts.upgrade ?? Task { [] }
        parts.feed.loading = [.messages, .tasks]
        recovered = Task { @MainActor [main = parts.main, feed = parts.feed] in
            for line in await upgrade.value { feed.addNotice(line) }
            await main.recover()
            feed.loading.remove(.messages)
        }
        entries.onDrained { [weak self] in
            self?.settlePointing()
            self?.updatePowerAssertion()
        }
        // 主 Agent 忙闲(ADR-0017 第 5 条前半句):开跑当场重算;收尾汇到下一拍再算——一轮收尾紧跟下一轮开跑
        // (false 后马上 true)时不在中间放掉又建上。收尾也照旧放指点钉住的元素
        main.onRunningChanged = { [weak self] running in
            guard running else {
                Task { @MainActor [weak self] in self?.updatePowerAssertion() }
                self?.settlePointing()
                return
            }
            self?.updatePowerAssertion()
        }
    }

    /// 说出的一句话:钉住它带的指点(按批归属),交给语音入口
    func utterance(_ captured: CapturedUtterance) {
        if let owner = captured.pointedOwner {
            pins.hold(owner: owner, pointedCount: captured.pointedCount, refs: captured.pointedRefs)
        }
        entries.utterance(captured)
    }

    // MARK: - MCP 出了问题(2026-12-21,ADR-0018)

    /// MCP 出了问题让该知道的 agent 知道:挂了这个 server 的干活 Agent,正在跑的往那次运行的插队格捎一句事实
    /// (池子自己按 profile 过滤,一次运行内同一件只插一条);主 Agent 自己挂了这个 server、且正在一轮里跑的,
    /// 同样捎一句,同一件事半个钟内不重复——那句话已在账上,反复插只是吵。插话没放进去的不记时刻,
    /// 同一件事再来照插。都不在跑就不动:问题记在 MCP 接线里,任务结果会带上,
    /// 主 Agent 下一轮开工准备也会再遇一次、再捎一次。只给事实,不替它决定下一步
    func noteMCPProblem(_ problem: MCPProblem) {
        pool?.noteMCPProblem(problem)
        guard main.profile.mcpServers.contains(problem.server), main.isRunning else { return }
        let key = "\(problem.server):\(problem.kind.rawValue)"
        guard steerThrottle.shouldSteer(key: key, now: Date()) else { return }
        guard main.steer(title: "MCP server「\(problem.server)」", text: problem.agentNotice) else { return }
        steerThrottle.mark(key: key, at: Date())
    }

    /// 主 Agent 闲下来、看板上没有在途任务、入口也没有还没交给 hub 的话:放掉指点钉住的元素;
    /// 指点截图的槽同口径清一次(ADR-0019 P3)——全收尾了还没被观察取走,就是这句话没引发任何观察
    func settlePointing() {
        let mainRunning = main.isRunning
        let tasksInFlight = board.allCards.contains { !$0.column.isFinished }
        let drained = entries.isDrained
        pins.releaseIfSettled(mainRunning: mainRunning, tasksInFlight: tasksInFlight, entriesDrained: drained)
        if !mainRunning, !tasksInFlight, drained { clearScreenshots?() }
    }

    /// 防睡保跑(ADR-0017 第 5 条前半句):主 Agent 在跑一轮、看板上有没结束的任务、入口里还有没交完的话,
    /// 任一在就持一个「阻止空闲睡眠」断言,全部结束立刻放(停在等放行上的卡也算在途;
    /// 只是在等解锁的不算,ADR-0073 决定 17)
    private func updatePowerAssertion() {
        let held = pool?.awaitingUnlock ?? []
        let tasksInFlight = board.allCards.contains { !$0.column.isFinished && !held.contains($0.taskID) }
        power?.setActive(main.isRunning || tasksInFlight || !entries.isDrained)
    }

    /// 应用退出前放掉电源断言(绝不常驻;进程没了系统也会收走,这里显式放)
    func releasePowerForExit() {
        power?.releaseForExit()
    }

    /// 主 Agent 在本机的工具目录:它自己那几个 + 定时工具(只给主 Agent,ADR-0046)+ 待办工具(只给主 Agent,ADR-0052)
    /// + 日程工具(看的与写的,只给主 Agent,用户打开了「读取系统日历」才有,ADR-0055)+ 问用户(只给主 Agent,ADR-0063)
    /// + 与干活 Agent 同一套执行工具(MCP 的由组装根接在后面)
    static func mainLocalTools(own: MainAgentTools, execution: any ToolExecuting,
                               schedule: (any ToolExecuting)? = nil, todo: (any ToolExecuting)? = nil,
                               calendar: [any ToolExecuting] = [], ask: (any ToolExecuting)? = nil) -> any ToolExecuting {
        CombinedTools([own] + (schedule.map { [$0] } ?? []) + (todo.map { [$0] } ?? []) + (ask.map { [$0] } ?? []) + calendar + [execution])
    }

    /// 主 Agent 的工具(能派的活取自路由表里的干活 Agent,4.5 第 7 条)。
    /// `profiles`:app 认得的全部干活 Agent,内建的加用户定义的(ADR-0016 第 1 条)——能派的类型按它对路由表,
    /// 一句话说明也从它取;默认只有内建的
    /// `skills`:skill 库(ADR-0030);给了才有 load_skill,主 Agent 的系统提示词与 `$名字` 点名也接它。
    /// `todo`:待办账(ADR-0056),`dispatch_task` 带待办编号时在它上面验与记;nil = 不接
    static func mainTools(routes: RouteTable, board: TaskLedger, skills: MainAgentSkills? = nil, memory: MemoryAccess? = nil,
                          profiles: [AgentProfile] = AgentProfile.builtinWorkers,
                          todo: (any TodoStoring)? = nil) -> MainAgentTools {
        let kinds = BuiltinRoutes.routeRules(for: .empty, workers: profiles.map(\.id)).dispatchableKinds(in: routes).map { kind in
            (id: kind, summary: profiles.first { $0.id == kind }?.summary ?? kind)
        }
        return MainAgentTools(kinds: kinds, board: board, port: nil, memory: memory, skills: skills, todo: todo)
    }

    /// 等看板启动流程走完再按顺序接上(在后台任务里跑,不挡启动)
    func start(after boardStartup: Task<TaskBoardStartup.Outcome, Never>) async {
        let outcome = await boardStartup.value
        // 看板重放完:先跟上看板写任务档案(扫一遍已结束的卡补缺),待办交接的协调器同一刻接上(重放里已结束的
        // 卡当场补勾或标「没办成」,ADR-0056),再接干活 Agent——之后结束的卡一张不漏
        archiving = archiver?.follow(board)
        todoFollowing = todoHandoff?.follow()
        let hub = self.hub
        let pool = WorkerAgentPool(runners: workers, startupBoundary: outcome.logBoundary, eventsUnderRoot: { root in
            (try? await hub.store?.events(rootSeq: root).events) ?? []
        }, screen: main.screenOccupancy, mcp: mcp, history: { [board] taskID in
            // 重启前结束的任务接着做:从看板上认它的种类、会话与轮次
            board.card(taskID: taskID).flatMap(WorkerAgentPool.Ended.init)
        }, recordedChildren: { [board] in board.spawnedByParent() })
        // 上次进程留下、没来得及跑的 Webhook / 定时直通事件:不自动跑,消息列表出来源标签标「未处理」
        pool.onDiscardedEntry = { [feed] event in
            feed.addUnprocessedInput(text: EntryEventText.title(event), source: EntryEventText.source(of: event.type) ?? .webhook,
                                     recordedAt: event.recordedAt)
        }
        // 干活 Agent 能派的种类与主 Agent 是同一份(/reload 换了也跟着换)
        pool.dispatchKinds = { [tools] in tools.dispatchableKinds }
        pool.onLongChain = { [feed, board] count, top in
            let subject = board.card(taskID: top).map { "「\(TaskKinship.name(TaskFeedBridge.entry($0)))」" } ?? ""
            feed.addNotice("\(subject)这件事已经接连派出 \(count) 件,还在继续。不想让它再派,在它的卡上停掉。")
        }
        self.pool = pool
        // 锁屏排队(ADR-0073):派活回执说一声;只是在等解锁的不算在跑
        tools.dispatchNote = { [weak pool] in pool?.lockNote(kind: $0) }
        pool.onPumped = { [weak self] in self?.updatePowerAssertion() }
        pool.plugins = plugins
        pool.reissueOutcome = { event, parent in _ = await hub.receive(event, from: PluginRoutes.nodeID, after: parent) }
        if let plugins {
            main.stepNotes = { await plugins.notes(for: .main) }
            main.pluginRoster = { [weak self] in
                guard let self else { return nil }
                return plugins.roster(for: main.profile, among: [main.profile] + workers.map(\.profile))
            }
        }
        let reissue = Self.appFailureReissue(hub: hub)
        pool.reissueFailure = reissue
        tools.reissueFailure = reissue
        // 逐个接时中途可能有 /reload 换了一批(接节点要等 hub):接之前核对它还在,去掉的不再接回来
        for id in workers.map(\.profile.id) where workers.contains(where: { $0.profile.id == id }) {
            await hub.connect(WorkerAgentNode(id: id, pool: pool))
        }
        // 主 Agent 先接回上一场对话(知道收件口里还没读的输入),再建它的口、从「待取」接着取
        await recovered.value
        let port = await MainAgentPort.prepare(runner: main, hub: hub, boundary: outcome.logBoundary, skills: tools.skills)
        self.port = port
        tools.attach(port)
        port.onUserInput = { [weak pool] in pool?.resetPeerStreaks() }
        await hub.connect(MainAgentNode(port: port))
        // 收结果的两类节点都接上了,才补上次没结果的动作、接插件节点
        await plugins?.connect(to: hub, boundary: outcome.logBoundary)
        bridge.start(board: board)
        feed.loading.remove(.tasks)
        let changes = board.cardChanges()
        settling = Task { @MainActor [weak self] in
            for await card in changes {
                if card.column.isFinished { self?.settlePointing() }
                self?.updatePowerAssertion() // 防睡保跑:卡一走就重算(派下就持,收尾放)
            }
        }
        entries.open()
        // 重启前收下、还没读的输入接着处理(ADR-0033 第 1 节第 8 条)
        main.beginServing()
    }

    /// 来源写死 app、只收 task.failed:别的类型在这里拒掉,不靠路由表(用户的表没写 app 节点时 hub 不拦)
    static func appFailureReissue(hub: EventHub) -> AppFailureReissue {
        { event, parent in
            guard event.type == "task.failed" else { return nil }
            return await hub.receive(event, from: BuiltinRoutes.appSource, after: parent)
        }
    }

    /// 应用退出前:等记忆的后台写做完,最多等 `timeout`(没接记忆直接返回)
    @discardableResult
    func waitForMemoryWrites(timeout: Duration = .seconds(2)) -> Bool {
        archiver?.waitForPendingWrites(timeout: timeout) ?? true
    }

    /// 任务卡、审批卡与问卡上的手动操作(放行、停止、读步骤全文)
    var taskActions: ChatTaskActions {
        ChatTaskActions(approvals: approvals, stop: { [weak self] taskID in self?.pool?.stopFromCard(taskID: taskID) },
                        stepDetail: { [sessions] journalID, callID in
                            // 读文件放到后台,不卡界面
                            await sessions.taskStepResult(sessionID: journalID, callID: callID)
                        },
                        stepUsage: { [sessions] journalID, callID in
                            await sessions.stepUsage(sessionID: journalID, callID: callID).map(TaskTokenUsage.init)
                        },
                        backfill: { [weak self] taskID in
                            guard let self, let card = board.card(taskID: taskID) else { return }
                            backfill.request(card)
                        }, questions: questions)
    }
}

/// 这一批指向的应用(ADR-0051):`PointingPins` 钉一批时写(MainActor),
/// `ActionTarget` 每次解析时读(任意线程)——两边不共享隔离域,用带锁的小盒子装
final class PointedAppBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<FrontmostApp?>(initialState: nil)

    var value: FrontmostApp? {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
}

/// 指点钉住的元素(ADR-0019)放多久:拆分后话交出去这一批就结束了,任务还要按 ref 操作那些元素,
/// 所以钉到下一句带指点的话(新的一句认指点前先放之前已交出的批)或这件事做完
/// (主 Agent 闲下来、看板上没有在途任务、入口交完)。批号单调发号、绝不复用,
/// 与查找落表的合法凭证(`AXSnapshotter` 的 liveGenerations)是同一个数。
/// 钉一批时记下「所指的应用」(ADR-0051):这一批第一个带 ref 的指向按 ref 查属主——
/// 观察与 `look` 在没有任务目标时先看它,不落到「最近前台的他应用」
@MainActor
final class PointingPins {
    private let release: @MainActor (UInt64) -> Void
    /// 按 ref 查所指元素属主的应用(查不到 = nil;组装根从 ref 表接)
    private let appOfRef: @MainActor (String) -> FrontmostApp?
    /// 这一批指向的应用,`ActionTarget` 经它读
    let pointedApp: PointedAppBox
    /// 已交出、还钉着的批(按归属;新的一句认指点时先放,全收尾时一起放)
    private var heldOwners: Set<UInt64> = []
    private var next: UInt64 = 0

    init(release: @escaping @MainActor (UInt64) -> Void,
         appOfRef: @escaping @MainActor (String) -> FrontmostApp? = { _ in nil },
         pointedApp: PointedAppBox = PointedAppBox()) {
        self.release = release
        self.appOfRef = appOfRef
        self.pointedApp = pointedApp
    }

    /// 单调发号:每批一个,绝不复用(从 1 起,0 不发)
    func nextOwner() -> UInt64 {
        next &+= 1
        return next
    }

    /// 这句话带了指点:先放之前已交出的批,再钉这一批;count 为 0 不动(既不放旧的、也不钉新的)。
    /// `refs` 是这一批指向里带 ref 的那些:取第一个查出所指的应用记下(没有 ref 或查不到就清掉)
    func hold(owner: UInt64, pointedCount: Int, refs: [String] = []) {
        guard pointedCount > 0 else { return }
        for old in heldOwners { release(old) } // 认新:旧的先放(旧号不复用,不会放到自己头上)
        heldOwners = [owner]
        pointedApp.value = refs.first.flatMap(appOfRef)
    }

    /// 这件事做完了才放:主 Agent 闲着、没有在途任务、入口里也没有还没交给主 Agent 的话(带指点的那句可能还在队尾上)。
    /// 所有已交出的批一起放;所指的应用跟着放掉,动作目标回到原样
    func releaseIfSettled(mainRunning: Bool, tasksInFlight: Bool, entriesDrained: Bool) {
        guard !heldOwners.isEmpty, !mainRunning, !tasksInFlight, entriesDrained else { return }
        let owners = heldOwners
        heldOwners = []
        pointedApp.value = nil
        for owner in owners { release(owner) }
    }
}

/// 主 Agent 侧系统插话(MCP 出了问题这类事实)的节流:同一件事(键,如「server:类别」)窗口内只放行一次——
/// 那句话已在账上,反复插只是吵。时刻在插话成功后才记:没插进去的(正在跑的这一轮刚好收尾),同一件事再来照放
struct SteerThrottle {
    /// 同一件事多久内不往主 Agent 的账上重复插
    static let window: TimeInterval = 1_800

    private var steered: [String: Date] = [:]

    /// 这一件现在该不该插
    func shouldSteer(key: String, now: Date) -> Bool {
        guard let last = steered[key] else { return true }
        return last.timeIntervalSince(now) <= -Self.window
    }

    /// 插话成功后记时刻
    mutating func mark(key: String, at: Date) { steered[key] = at }
}
