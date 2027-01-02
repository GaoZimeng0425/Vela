import AgentCore
import EventCore
import Foundation
import MCPServer
import Session
import SessionCore
import TaskBoard

/// 干活 Agent 的节点适配器(ADR-0024 4.2 第 5 条):一种活一个节点(id = 任务类型),都交给同一个 WorkerAgentPool。
/// 事件一到就收下、立即返回——任务事件排进池子,捎话与停止当场按任务号处理;
/// 适配器要是占着事件等运行结束,捎话与停止就会压在后面,等任务跑完才被读到。
/// 直通来的 webhook.* / schedule.*(用户表把它们路由给干活 Agent)先套成一件任务再走同一条路(passThrough)。
struct WorkerAgentNode: EventNode {
    let id: String
    let pool: WorkerAgentPool

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        if EntryEventText.source(of: event.type) != nil {
            try await pool.passThrough(event, emit: emit, node: id)
        } else {
            try await pool.receive(event, emit: emit, node: id)
        }
    }
}

/// 收下时套不上的投递:抛给 hub,这条记「出错」带原因,接着取下一条(ADR-0023 第 10 节第 3 条)
struct WorkerDeliveryRejected: Error, CustomStringConvertible {
    let description: String
    /// 启动界线以下的待取投递(上次进程留下的):不接着做,没跑完的任务由组装根补发失败(ADR-0023 第 10 节第 5 条)
    static let discardedOnRestart = WorkerDeliveryRejected(description: "进程重启时丢弃")
}

/// 全部干活 Agent 的运行与排队(ADR-0024 4.2 第 5、8、9 条):
/// - 任务事件:有空位就起一次运行,没空位排队(先来后到);空位 = 这种活没到并发上限,且会动键鼠的活要屏幕没人占着(全机同一时刻只归一个 Agent);
/// - 捎话:在跑的放进那次运行的插队格;排队中的附在任务上,开工后第一个步边界读到;已经结束的打开它原来的会话再开一轮
///   (先发一条「重新开始」进度让卡回到「已派」,之后与新任务同一套排队),开不了的回一条带原因的 task.undelivered;
/// - 停止:在跑的取消那次运行(交「已停止」的失败);排队中的拿掉、自己发同样的失败,不起运行;已经结束的回「没送到」;
/// - 运行中的进度与结果都经那条任务事件的产出句柄交回(深度、根序号由 hub 推算),同一件任务的事件按先后交。
/// 放话、停止与运行结束都在主线程上依次发生,不会两头同时发生;运行收尾时插队格已关、结果还没发出的那一小段里到的
/// 捎话与停止,等结果发出之后再处理:捎话接着开下一轮(这次是被停下的除外),停止回「没送到」——看板要求「没送到」落在已结束的卡上。
@MainActor
final class WorkerAgentPool {
    struct Waiting {
        let task: WorkerTask
        let dispatch: EmitHandle
        var notices: [UserMessage] = []
        /// 等结果之后接着同一轮:卡还是进行中,不再发「开工」
        var continuation = false
        /// 排进队的时刻;因为锁屏等过(ADR-0073 决定 15)
        var queuedAt = Date()
        var heldByLock = false
    }

    struct Running {
        let task: WorkerTask
        let dispatch: EmitHandle
        /// 跑它的那一个:重新加载换了一批之后,插话还得找它
        let runner: any WorkerRunning
        @MainActor var profile: AgentProfile { runner.profile }
        /// 开工时刻(任务收尾时从 MCP 的问题记录里取这段时间的事实,ADR-0018)
        let startedAt = Date()
        /// 已经往这次运行插过的事实(server:类别):一次运行里同一件只插一条,插进去了才记——
        /// 放不进的(收尾中)不记,事实会由结果事件带上
        var steeredProblems: Set<String> = []
        var run: Task<Void, Never>?
        /// 收尾时才到、等结果发出后再回「没送到」的捎话与停止
        var late: [(handle: EmitHandle, of: Undelivered, message: UserMessage?)] = []
        /// 会话打开、插队格可用了没有(收到过 .started)
        var started = false
        /// 会话打开之前到的捎话:打开时按先后放进插队格
        var unstarted: [(handle: EmitHandle, message: UserMessage)] = []
        /// 用户在任务卡 / 任务面板上点了停止:「已停止」的结果带上来源,主 Agent 据此转述
        var stoppedByUser = false
        /// 上级被停、连带停的
        var cascaded = false
        var continuation = false
        /// 停止到的那一刻还有下级没回来(连带停会当场把它们停掉,结账时就数不出来了)
        var stoppedWhileWaiting = false
    }

    /// 正在核对旧会话、还没排进队的那件:这当口又到的捎话与停止记在这里
    struct Revival {
        var notices: [(handle: EmitHandle, message: UserMessage)] = []
        /// 卡上点过停止
        var stoppedByUser = false
        /// 主 Agent 的停止:取消得了重开就算送到,本来就接不上的回「没送到」
        var stops: [EmitHandle] = []
        var cascaded = false
        var stopped: Bool { stoppedByUser || cascaded || !stops.isEmpty }
    }

    /// 没送到的是什么
    enum Undelivered: String {
        case notice, stop
    }

    private(set) var runners: [String: any WorkerRunning]
    /// 本次打开日志库时的启动界线:不大于它的投递是上次进程留下的
    let startupBoundary: Int
    /// 屏幕占用登记,与各运行器同一份:会动屏幕的任务从开工占到结束;主 Agent 占着时排队
    let screen: ScreenOccupancy
    var waiting: [Waiting] = []
    var running: [String: Running] = [:]
    /// 本进程里结束的任务;重启前结束的问 `history`(看板)
    var ended: [String: Ended] = [:]
    var reviving: [String: Revival] = [:]
    /// 谁派了谁、还在路上的是什么(ADR-0044)
    var delegations = WorkerDelegations()
    /// 说完了、派出去的还没回来的
    var suspended: [String: SuspendedTask] = [:]
    /// 能派的种类:组装根接成主 Agent 那一份;没接时就是手上的运行器
    lazy var dispatchKinds: @MainActor () -> [(id: String, summary: String)] = { [unowned self] in
        runners.values.map { (id: $0.profile.id, summary: $0.profile.summary) }.sorted { $0.id < $1.id }
    }

    var makeTaskID: @MainActor () -> String = MainAgentTools.randomTaskID
    /// 判锁屏排队过没过期用(测试换)
    var now: @MainActor () -> Date = { Date() }
    /// 队列看过一遍之后(组装根据此重算防睡)
    var onPumped: (@MainActor () -> Void)?
    /// 同一条链派到 `chainReminderCount` 件时提醒用户一次
    var onLongChain: (@MainActor (_ count: Int, _ topTaskID: String) -> Void)?
    /// 测试用:派活事件刚交出、还没送到
    var afterDispatch: (@MainActor (String) -> Void)?
    /// 每件任务连续被别的任务的捎话叫起来几次(ADR-0043)
    var peerStreaks: [String: Int] = [:]
    let history: @MainActor (String) -> Ended?
    /// 看板重放认得的家谱(上级 → 直接下级):重启以后池子自己的是空的,停止时靠它找到下级。停一次问一次
    var recordedChildren: @MainActor () -> [String: [String]]
    /// 本节点交不出去的失败由组装根代发(`AgentAssembly.appFailureReissue`);没接时不补
    var reissueFailure: AppFailureReissue?
    /// 插件的结果没人收时往上交(组装根接;没接时不补)
    var reissueOutcome: (@Sendable (SourceEvent, SubscriberEvent) async -> Void)?
    /// 插件的接线(ADR-0045):干活 Agent 的发事件工具与「做成了」那一行从它来;nil = 不接
    var plugins: PluginMounting?
    /// 测试用:捎话查过路由、事件还没交出
    var beforeNoticeEmit: (@MainActor () async -> Void)?
    /// 测试用闸门:任务池派活、停任务、交结果时,事件交给 hub 之前与之后各调一次(换路由表用)
    var routeProbe: (@MainActor (_ type: String, _ sent: Bool) async -> Void)?
    /// 每件任务交事件的队尾(同一件任务的事件按先后交回 hub)
    var emitTails: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// 每件任务已发的进度条数(进度事件的 id = 任务号:序号)
    var progressCounts: [String: Int] = [:]
    /// MCP 这一路的接线:任务收尾时从它取这段时间里挂载的 server 报过的问题,带进结果(ADR-0018);nil = 不接(测试)
    let mcp: MCPMounting?
    /// 测试用闸门:一次运行交回结果之后、池子发结果之前调(插队格已关、结果还没发出的那一小段)
    let afterRunReturned: (@MainActor (String) async -> Void)?
    /// 上次进程留下、还待取的直通事件(Webhook、定时):不自动跑,交给它在消息列表补一行「未处理」。
    /// 由组装根接到消息列表;没接时只是不显示(投递照样记出错)
    var onDiscardedEntry: (@MainActor (SubscriberEvent) -> Void)?
    /// 按根序号查日志里的事件(直通前查这条入口是否已套出过任务)
    let eventsUnderRoot: @Sendable (Int) async -> [SubscriberEvent]

    /// eventsUnderRoot:组装根传 `{ (try? await hub.store?.events(rootSeq: $0).events) ?? [] }`
    init(runners: [any WorkerRunning], startupBoundary: Int,
         eventsUnderRoot: @escaping @Sendable (Int) async -> [SubscriberEvent],
         screen: ScreenOccupancy, mcp: MCPMounting? = nil,
         history: @escaping @MainActor (String) -> Ended? = { _ in nil },
         recordedChildren: @escaping @MainActor () -> [String: [String]] = { [:] },
         afterRunReturned: (@MainActor (String) async -> Void)? = nil) {
        self.history = history
        self.recordedChildren = recordedChildren
        self.runners = Dictionary(uniqueKeysWithValues: runners.map { ($0.profile.id, $0) })
        self.startupBoundary = startupBoundary
        self.eventsUnderRoot = eventsUnderRoot
        self.screen = screen
        self.mcp = mcp
        self.afterRunReturned = afterRunReturned
        runners.forEach { equip($0) }
        screen.onRelease { [weak self] in self?.pump() }
    }

    /// 排队中的任务号,按先后
    var waitingTaskIDs: [String] { waiting.map(\.task.taskID) }

    /// 这种活还有没有排队或在跑的任务
    func hasWork(kind: String) -> Bool {
        waiting.contains { $0.task.kind == kind } || running.values.contains { $0.task.kind == kind }
            || suspended.values.contains { $0.task.kind == kind }
    }

    /// 运行中重新加载干活 Agent(ADR-0031):换成这一批。在跑的运行握着开工时的那份(旧配置跑完),
    /// 排队的与之后来的按新的起;新配置放宽了并发的,排队的当场看一遍能不能起
    func replaceRunners(_ newRunners: [any WorkerRunning]) {
        runners = Dictionary(uniqueKeysWithValues: newRunners.map { ($0.profile.id, $0) })
        newRunners.forEach { equip($0) }
        pump()
    }

    // MARK: - 收事件

    func receive(_ event: SubscriberEvent, emit: EmitHandle, node: String) throws {
        if event.type.hasPrefix("outcome.") { return receiveOutcome(event, emit: emit, node: node) }
        // 结果三类各节点都收得到,按收件的任务认领(上次进程留下的也要往上交,不按丢弃算)
        if let type = TaskEventType(event.type), type.isResult || type == .undelivered {
            return receiveResult(event, emit: emit, node: node)
        }
        guard event.seq > startupBoundary else { throw WorkerDeliveryRejected.discardedOnRestart }
        guard let type = TaskEventType(event.type), let taskID = event.subject, !taskID.isEmpty else {
            throw WorkerDeliveryRejected(description: "「\(event.type)」不是干活 Agent 收的任务事件,或没有任务号")
        }
        switch type {
        case .dispatch(let kind) where kind == node:
            guard waiting.allSatisfy({ $0.task.taskID != taskID }), running[taskID] == nil, suspended[taskID] == nil else {
                throw WorkerDeliveryRejected(description: "任务号 \(taskID) 已在排队或在跑,重复的派活不收")
            }
            // 套不上的派活:任务号已知,交一条失败,卡不会停在「已派」
            guard runners[kind] != nil else {
                return try refuse(taskID, handle: emit, detail: "任务说明读不出:没有 \(kind) 这种干活 Agent", agentGone: true)
            }
            guard case .object(let body) = event.body, case .string(let instruction)? = body["instruction"] else {
                return try refuse(taskID, handle: emit, detail: "任务说明读不出:正文没有 instruction")
            }
            // 直通来的任务带资料段(来历 + 夹好的外来正文):单独一个字段,模型看到的开场里接在说明后面;
            // 看板、档案、翻记录只取说明
            let material = if case .string(let text)? = body[Self.materialField] { text } else { "" }
            let folder: String? = if case .string(let path)? = body[ExternalFolder.key] { path } else { nil }
            let task = WorkerTask(taskID: taskID, kind: kind, instruction: instruction, material: material,
                                  triggerSeq: event.seq, rootSeq: event.rootSeq, folder: folder)
            // 上级在它送到之前就停了:不开工,照样留一条「已停止」
            if let byUser = noteArrival(taskID, rootSeq: event.rootSeq) {
                remember(task, sessionID: nil, halt: .stopped)
                return emitResult(task, handle: emit, result: Self.stoppedBeforeStart(journalID: nil, unread: 0),
                                  stoppedByUser: byUser)
            }
            waiting.append(Waiting(task: task, dispatch: emit))
            pump()
            supersedeIfLocked(task)
        case .notice(let kind) where kind == node:
            let text: String
            if case .object(let body) = event.body, case .string(let said)? = body["text"] { text = said } else { text = event.summary }
            notice(taskID, WorkerAgentRunner.noticeMessage(id: "event:\(event.seq)", text: EntryEventText.sanitized(text),
                                                           from: AgentNotice.sender(of: event)),
                   handle: emit)
            noticeArrived(taskID, from: AgentNotice.sender(of: event))
        case .stop(let kind) where kind == node:
            stop(taskID, handle: emit)
        default:
            throw WorkerDeliveryRejected(description: "节点 \(node) 不收「\(event.type)」")
        }
    }

    /// 套不上的派活:交「出错」的失败,再把这条投递记「出错」。
    /// agentGone:重新加载刚去掉这种 Agent,新表里没有本节点的声明,失败交不出去时以 app 名义补
    private func refuse(_ taskID: String, handle: EmitHandle, detail: String, agentGone: Bool = false) throws {
        progressCounts[taskID] = nil
        let result = WorkerTaskResult(outcome: .failed(.error, detail: detail), journalID: nil, noticesRead: 0, noticesUnread: 0)
        _ = noteArrival(taskID, rootSeq: handle.event.rootSeq)
        emitInOrder(taskID, handle: handle, addressed(Self.resultEvent(taskID, result: result), to: resultRecipient(of: taskID)),
                    asAppIfRefused: agentGone)
        throw WorkerDeliveryRejected(description: detail)
    }

    /// 任务卡、任务面板上的停止按钮(手动操作,不经事件,4.2 第 8 条):在跑的取消、排队中的拿掉并发「已停止」;已结束的什么都不做。
    /// 这样停下的,「已停止」结果里记上 `stoppedBy: user`:事件日志里留得下是用户按的,主 Agent 收到后转述(4.4 第 6 条)
    func stopFromCard(taskID: String) {
        // 主 Agent 的停止已经到了、还在收尾:这次停止算它的,不记成用户停的
        if running[taskID]?.late.contains(where: { $0.of == .stop }) == false { running[taskID]?.stoppedByUser = true }
        stop(taskID, handle: nil)
    }

    /// 停这一件本身(整棵怎么停见 `stop`)。handle:那条停止事件的句柄(卡上点的为 nil);cascaded:上级被停、连带停它
    func stopOne(_ taskID: String, handle: EmitHandle?, cascaded: Bool) {
        let byUser = handle == nil && !cascaded
        if cascaded {
            delegations.marks[taskID, default: RoundMarks()].cascadeStopped = true
            if isActive(taskID) || delegations.unarrived.contains(taskID) {
                delegations.marks[taskID, default: RoundMarks()].cascaded = true
            }
            haltIfFinished(taskID)
        }
        // 正在核对旧会话:取消这次重开
        if reviving[taskID] != nil {
            if let handle {
                reviving[taskID]?.stops.append(handle)
            } else if cascaded {
                reviving[taskID]?.cascaded = true
            } else {
                reviving[taskID]?.stoppedByUser = true
            }
        } else if let held = suspended.removeValue(forKey: taskID) {
            forwardUnread(taskID, [])
            remember(held.task, sessionID: held.result.journalID, halt: .stopped)
            emitResult(held.task, handle: held.dispatch,
                       result: WorkerTaskResult(outcome: .failed(.stopped, detail: nil), journalID: held.result.journalID,
                                                noticesRead: held.result.noticesRead, noticesUnread: 0, usage: held.result.usage),
                       stoppedByUser: byUser)
        } else if let index = waiting.firstIndex(where: { $0.task.taskID == taskID }) {
            let removed = waiting.remove(at: index)
            forwardUnread(taskID, removed.notices)
            remember(removed.task, sessionID: removed.task.resumes, halt: .stopped)
            let unread = removed.notices.filter { !$0.id.hasPrefix(Self.resultMessagePrefix) }.count
            emitResult(removed.task, handle: removed.dispatch,
                       result: Self.stoppedBeforeStart(journalID: removed.task.resumes, unread: unread), stoppedByUser: byUser)
        } else if running[taskID] != nil {
            if let handle { running[taskID]?.late.append((handle, .stop, nil)) }
            if cascaded { running[taskID]?.cascaded = true }
            running[taskID]?.run?.cancel()
        } else if delegations.unarrived.contains(taskID) {
            delegations.marks[taskID, default: RoundMarks()].stoppedBeforeArrival = byUser
        } else if let handle {
            emitUndelivered(taskID, handle: handle, of: .stop)
        }
    }

    private static func stoppedBeforeStart(journalID: String?, unread: Int) -> WorkerTaskResult {
        WorkerTaskResult(outcome: .failed(.stopped, detail: "还没开工就被停止"), journalID: journalID, noticesRead: 0, noticesUnread: unread)
    }

    // MARK: - MCP 出了问题(2026-12-21,ADR-0018)

    /// MCP 出了问题:挂了这个 server 的干活 Agent,正在跑的那几件往各自运行的插队格捎一句事实(哪个 server、
    /// 出了什么事、它的工具用不用得了),下一个步边界读到。一次运行里同一件(server、类别)只插一条;
    /// 排队的不附——它开工时自己的开工准备会现报一次,那时的事实才是新的;收尾中放不进的就算了,结果事件会带上
    func noteMCPProblem(_ problem: MCPProblem) {
        let key = "\(problem.server):\(problem.kind.rawValue)"
        for (taskID, run) in running {
            guard run.profile.mcpServers.contains(problem.server) else { continue }
            guard !run.steeredProblems.contains(key) else { continue }
            if run.runner.steer(taskID: taskID, Self.systemProblemMessage(problem)) {
                running[taskID]?.steeredProblems.insert(key)
            }
        }
    }

    // MARK: - 运行

    /// 按先后看排队的任务,有空位就起。
    func pump() {
        settleLockWait()
        var index = 0
        while index < waiting.count {
            let next = waiting[index]
            guard let runner = runners[next.task.kind], hasRoom(for: runner.profile) else {
                index += 1
                continue
            }
            waiting.remove(at: index)
            start(next, runner: runner)
        }
        resumeStranded()
        onPumped?()
    }

    private func hasRoom(for profile: AgentProfile) -> Bool {
        let busy = running.values
        if busy.filter({ $0.profile.id == profile.id }).count >= profile.maxConcurrent { return false }
        return !(profile.usesScreen && (screen.holder != nil || screen.isLocked))
    }

    private func start(_ item: Waiting, runner: any WorkerRunning) {
        let taskID = item.task.taskID
        running[taskID] = Running(task: item.task, dispatch: item.dispatch, runner: runner, continuation: item.continuation)
        // 当场占上(不等运行器开工):同一趟队列里后面会动屏幕的就排着
        if runner.profile.usesScreen {
            _ = screen.claim(.init(id: taskID, label: WorkerAgentRunner.screenLabel(item.task)))
        }
        running[taskID]?.run = Task { @MainActor [weak self] in
            // 排队时附上的话由运行器在开工时放进这次运行的插队格:开工后第一个步边界读到
            let result = await runner.run(item.task, notices: item.notices) { progress in
                if case .started = progress {
                    if !item.continuation { self?.emitProgress(item.task, progress, handle: item.dispatch) }
                    self?.flushUnstarted(taskID)
                } else {
                    self?.emitProgress(item.task, progress, handle: item.dispatch)
                }
            }
            await self?.afterRunReturned?(taskID)
            self?.finish(taskID, result)
        }
    }

    private func finish(_ taskID: String, _ result: WorkerTaskResult) {
        guard let run = running.removeValue(forKey: taskID) else { return }
        // 这件任务跑的这段时间里,它挂的 MCP server 报过问题:结果带上事实(哪台 server、出了什么事),
        // 主 Agent 转述时说得清是 MCP(ADR-0018);已停止的不带
        let facts = mcp.map { $0.problems(since: run.startedAt, servers: run.profile.mcpServers).map(\.agentNotice) } ?? []
        var settled = Self.withMCPFacts(result, facts: facts)
        let stopAsked = run.stoppedByUser || run.cascaded || run.late.contains { $0.of == .stop }
        // 这一轮没人读到的:插队格里剩的、没放进去的、会话没打开攒下的
        let unread = settled.unread + run.late.compactMap(\.message) + run.unstarted.map(\.message)
        // 派过活的任务做完了还有没读的、没回来的:不交结果,接着做或等着;要它停的就当停下了
        if case .completed = settled.outcome,
           delegations.children[taskID] != nil || delegations.questions[taskID] != nil {
            if !stopAsked, holdBack(run, result: settled, mail: unread) { return }
            if stopAsked, run.stoppedWhileWaiting || outstanding(taskID) > 0 || !unread.isEmpty { settled = Self.stopped(settled) }
        }
        // 停止到的时候已经在收尾、结果不是「已停止」:那次停止没送到;收尾时才到的捎话同样
        let stopped = if case .failed(.stopped, _) = settled.outcome { true } else { false }
        // 停得太晚、任务其实做完了的,也算停过:别的任务的捎话不叫它
        let halted = stopped || stopAsked
        forwardUnread(taskID, unread)
        remember(run.task, sessionID: settled.journalID ?? run.task.resumes, halt: halted ? .stopped : nil)
        emitResult(run.task, handle: run.dispatch, result: settled, stoppedByUser: stopped && run.stoppedByUser)
        screen.release(id: taskID)
        // 会话没打开就收了场:开工前攒下的话没人读
        for item in run.unstarted where !item.message.id.hasPrefix(Self.resultMessagePrefix) {
            emitUndelivered(taskID, handle: item.handle, of: .notice, reason: "这一轮的会话打不开")
        }
        handleLate(taskID, run.late.filter { $0.message?.id.hasPrefix(Self.resultMessagePrefix) != true },
                   stopped: stopped, stoppedFromOutside: run.stoppedByUser || run.cascaded)
        pump()
    }

    private static func stopped(_ result: WorkerTaskResult) -> WorkerTaskResult {
        WorkerTaskResult(outcome: .failed(.stopped, detail: nil), journalID: result.journalID, noticesRead: result.noticesRead,
                         noticesUnread: result.noticesUnread, usage: result.usage)
    }

    /// 收尾时才到的:捎话接着开下一轮;停止要赢——这次是被停下的、用户在卡上点过停止、随上级连带停的、或后面还跟着停止的,不再叫起来。
    /// 停止没赶上的回「没送到」
    func handleLate(_ taskID: String, _ late: [(handle: EmitHandle, of: Undelivered, message: UserMessage?)],
                    stopped: Bool, stoppedFromOutside: Bool) {
        let revives = !stopped && !stoppedFromOutside && !late.contains { $0.of == .stop }
        var messages: [(EmitHandle, UserMessage)] = []
        for item in late {
            // 停下了:那条停止不用回话,记的件数不留
            if item.of == .stop, stopped {
                delegations.stoppedBelow[item.handle.event.seq] = nil
                continue
            }
            if revives, let message = item.message {
                messages.append((item.handle, message))
            } else {
                emitUndelivered(taskID, handle: item.handle, of: item.of, reason: item.of == .notice && !revives ? "已被停止" : nil)
            }
        }
        for (handle, message) in messages { notice(taskID, message, handle: handle) }
    }

    func remember(_ task: WorkerTask, sessionID: String?, halt: Halt?) {
        ended[task.taskID] = Ended(kind: task.kind, sessionID: sessionID, round: task.round, instruction: task.instruction, halt: halt)
    }

    /// 上一轮是怎么结束的:本进程记的,没有就问看板;没结束过为 nil
    func lastEnd(of taskID: String) -> Ended? { ended[taskID] ?? history(taskID) }
}
