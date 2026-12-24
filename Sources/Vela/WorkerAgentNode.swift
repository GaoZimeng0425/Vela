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
    private struct Waiting {
        let task: WorkerTask
        let dispatch: EmitHandle
        var notices: [UserMessage] = []
    }

    private struct Running {
        let task: WorkerTask
        let dispatch: EmitHandle
        let profile: AgentProfile
        /// 开工时刻(任务收尾时从 MCP 的问题记录里取这段时间的事实,ADR-0018)
        let startedAt = Date()
        /// 已经往这次运行插过的事实(server:类别):一次运行里同一件只插一条,插进去了才记——
        /// 放不进的(收尾中)不记,事实会由结果事件带上
        var steeredProblems: Set<String> = []
        var run: Task<Void, Never>?
        /// 收尾时才到、等结果发出后再回「没送到」的捎话与停止
        var late: [(handle: EmitHandle, of: Undelivered, message: UserMessage?)] = []
        /// 用户在任务卡 / 任务面板上点了停止:「已停止」的结果带上来源,主 Agent 据此转述
        var stoppedByUser = false
    }

    /// 结束了的任务接着做要用的几样
    struct Ended: Sendable, Equatable {
        let kind: String
        /// 原来那场会话;没开工过为 nil
        let sessionID: String?
        let round: Int
        let instruction: String
    }

    /// 没送到的是什么
    enum Undelivered: String {
        case notice, stop
    }

    private var runners: [String: WorkerAgentRunner]
    /// 本次打开日志库时的启动界线:不大于它的投递是上次进程留下的
    private let startupBoundary: Int
    /// 屏幕占用登记,与各运行器同一份:会动屏幕的任务从开工占到结束;主 Agent 占着时排队
    private let screen: ScreenOccupancy
    private var waiting: [Waiting] = []
    private var running: [String: Running] = [:]
    /// 本进程里结束的任务;重启前结束的问 `history`(看板)
    private var ended: [String: Ended] = [:]
    private let history: @MainActor (String) -> Ended?
    /// 每件任务交事件的队尾(同一件任务的事件按先后交回 hub)
    private var emitTails: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// 每件任务已发的进度条数(进度事件的 id = 任务号:序号)
    private var progressCounts: [String: Int] = [:]
    /// MCP 这一路的接线:任务收尾时从它取这段时间里挂载的 server 报过的问题,带进结果(ADR-0018);nil = 不接(测试)
    private let mcp: MCPMounting?
    /// 测试用闸门:一次运行交回结果之后、池子发结果之前调(插队格已关、结果还没发出的那一小段)
    private let afterRunReturned: (@MainActor (String) async -> Void)?
    /// 上次进程留下、还待取的直通事件(Webhook、定时):不自动跑,交给它在消息列表补一行「未处理」。
    /// 由组装根接到消息列表;没接时只是不显示(投递照样记出错)
    var onDiscardedEntry: (@MainActor (SubscriberEvent) -> Void)?
    /// 按根序号查日志里的事件(直通前查这条入口是否已套出过任务)
    private let eventsUnderRoot: @Sendable (Int) async -> [SubscriberEvent]

    /// eventsUnderRoot:组装根传 `{ (try? await hub.store?.events(rootSeq: $0).events) ?? [] }`
    init(runners: [WorkerAgentRunner], startupBoundary: Int,
         eventsUnderRoot: @escaping @Sendable (Int) async -> [SubscriberEvent],
         screen: ScreenOccupancy, mcp: MCPMounting? = nil,
         history: @escaping @MainActor (String) -> Ended? = { _ in nil },
         afterRunReturned: (@MainActor (String) async -> Void)? = nil) {
        self.history = history
        self.runners = Dictionary(uniqueKeysWithValues: runners.map { ($0.profile.id, $0) })
        self.startupBoundary = startupBoundary
        self.eventsUnderRoot = eventsUnderRoot
        self.screen = screen
        self.mcp = mcp
        self.afterRunReturned = afterRunReturned
        screen.onRelease { [weak self] in self?.pump() }
    }

    /// 排队中的任务号,按先后
    var waitingTaskIDs: [String] { waiting.map(\.task.taskID) }

    /// 这种活还有没有排队或在跑的任务
    func hasWork(kind: String) -> Bool {
        waiting.contains { $0.task.kind == kind } || running.values.contains { $0.task.kind == kind }
    }

    /// 运行中重新加载干活 Agent(ADR-0031):换成这一批。在跑的运行握着开工时的那份(旧配置跑完),
    /// 排队的与之后来的按新的起;新配置放宽了并发的,排队的当场看一遍能不能起
    func replaceRunners(_ newRunners: [WorkerAgentRunner]) {
        runners = Dictionary(uniqueKeysWithValues: newRunners.map { ($0.profile.id, $0) })
        pump()
    }

    // MARK: - 收事件

    func receive(_ event: SubscriberEvent, emit: EmitHandle, node: String) async throws {
        guard event.seq > startupBoundary else { throw WorkerDeliveryRejected.discardedOnRestart }
        guard let type = TaskEventType(event.type), let taskID = event.subject, !taskID.isEmpty else {
            throw WorkerDeliveryRejected(description: "「\(event.type)」不是干活 Agent 收的任务事件,或没有任务号")
        }
        switch type {
        case .dispatch(let kind) where kind == node:
            guard waiting.allSatisfy({ $0.task.taskID != taskID }), running[taskID] == nil else {
                throw WorkerDeliveryRejected(description: "任务号 \(taskID) 已在排队或在跑,重复的派活不收")
            }
            // 套不上的派活:任务号已知,交一条失败,卡不会停在「已派」
            guard runners[kind] != nil else {
                return try refuse(taskID, handle: emit, detail: "任务说明读不出:没有 \(kind) 这种干活 Agent")
            }
            guard case .object(let body) = event.body, case .string(let instruction)? = body["instruction"] else {
                return try refuse(taskID, handle: emit, detail: "任务说明读不出:正文没有 instruction")
            }
            // 直通来的任务带资料段(来历 + 夹好的外来正文):单独一个字段,模型看到的开场里接在说明后面;
            // 看板、档案、翻记录只取说明
            let material = if case .string(let text)? = body[Self.materialField] { text } else { "" }
            let task = WorkerTask(taskID: taskID, kind: kind, instruction: instruction, material: material,
                                  triggerSeq: event.seq, rootSeq: event.rootSeq)
            waiting.append(Waiting(task: task, dispatch: emit))
            pump()
        case .notice(let kind) where kind == node:
            let text: String
            if case .object(let body) = event.body, case .string(let said)? = body["text"] { text = said } else { text = event.summary }
            await notice(taskID, WorkerAgentRunner.noticeMessage(id: "event:\(event.seq)", text: text), handle: emit)
        case .stop(let kind) where kind == node:
            stop(taskID, handle: emit)
        default:
            throw WorkerDeliveryRejected(description: "节点 \(node) 不收「\(event.type)」")
        }
    }

    // MARK: - 直通

    /// 直通任务事件里资料段的字段名(看板不读它)。
    /// 不变式:写入方必须先用 EventInputLabel.escape 转义(EntryEventText.passThroughMaterial 已做),
    /// 否则外来正文能在干活 Agent 的开场里伪造出〔…〕标签行与资料段起头行
    static let materialField = "material"

    /// 直通任务的任务号:入口事件的序号 + 干活 Agent 类型——同一条入口直通给几种干活 Agent 就是几件任务,
    /// 各自建卡、各自结果、重启时各自补失败;同一条入口对同一种干活 Agent 只套出一件(重交时 hub 按 id 去重)
    static func passThroughTaskID(_ entry: SubscriberEvent, kind: String) -> String {
        "ev-\(entry.seq)-\(kind)"
    }

    /// 直通(ADR-0024 4.10):用户表把 webhook.* / schedule.* 直接路由给这种干活 Agent 时,套成一条 task.<kind>
    /// 经本节点的产出句柄交回——说明取自配置(看板卡上显示它),外来正文只进资料段;之后看板建卡、本节点接活,
    /// 与主 Agent 派的活走同一条路(路由规则 8 保证这条 task.<kind> 能回到本节点与看板)。
    /// 等 hub 收下(或说重复)再返回:返回之后这条入口投递才记「已处理」。
    /// 先查日志:这条入口已经套出过这件任务(上次交进了日志、投递却没来得及记完)就不再交,也不报「未处理」。
    /// 已知限制:查日志出错时 eventsUnderRoot 返回空,重启时这条会多报一行「未处理」(不影响任务本身)
    /// 上次进程留下、还待取的:不自动跑,交给 onDiscardedEntry 上屏「未处理」,投递记出错
    func passThrough(_ event: SubscriberEvent, emit: EmitHandle, node: String) async throws {
        let taskID = Self.passThroughTaskID(event, kind: node)
        let logged = await eventsUnderRoot(event.rootSeq)
        if logged.contains(where: { $0.type == "task.\(node)" && $0.subject == taskID }) { return }
        guard event.seq > startupBoundary else {
            onDiscardedEntry?(event)
            throw WorkerDeliveryRejected.discardedOnRestart
        }
        guard runners[node] != nil else { throw WorkerDeliveryRejected(description: "没有 \(node) 这种干活 Agent,直通不了") }
        guard let instruction = EntryEventText.instruction(event) else {
            throw WorkerDeliveryRejected(description: "「\(event.type)」的正文没有 instruction,直通不了")
        }
        guard TaskDispatchReceipt.isWellFormedTaskID(taskID) else {
            throw WorkerDeliveryRejected(description: "直通任务号 \(taskID) 写法不合格,直通不了")
        }
        let dispatch = SourceEvent(
            id: taskID, type: "task.\(node)", subject: taskID, summary: EntryEventText.title(event),
            body: .object(["instruction": .string(instruction),
                           Self.materialField: .string(EntryEventText.passThroughMaterial(event))]))
        // 重复 = 早就交进去了,按成功
        guard await emit.submit(dispatch) != .refused else {
            throw WorkerDeliveryRejected(description: "直通的 task.\(node) 没交进事件日志(路由表没声明 \(node) 产出它,或日志库写不进)")
        }
    }

    /// 套不上的派活:交「出错」的失败,再把这条投递记「出错」
    private func refuse(_ taskID: String, handle: EmitHandle, detail: String) throws {
        progressCounts[taskID] = nil
        let result = WorkerTaskResult(outcome: .failed(.error, detail: detail), journalID: nil, noticesRead: 0, noticesUnread: 0)
        emitInOrder(taskID, handle: handle, Self.resultEvent(taskID, result: result))
        throw WorkerDeliveryRejected(description: detail)
    }

    /// 任务卡、任务面板上的停止按钮(手动操作,不经事件,4.2 第 8 条):在跑的取消、排队中的拿掉并发「已停止」;已结束的什么都不做。
    /// 这样停下的,「已停止」结果里记上 `stoppedBy: user`:事件日志里留得下是用户按的,主 Agent 收到后转述(4.4 第 6 条)
    func stopFromCard(taskID: String) {
        // 主 Agent 的停止已经到了、还在收尾:这次停止算它的,不记成用户停的
        if running[taskID]?.late.contains(where: { $0.of == .stop }) == false { running[taskID]?.stoppedByUser = true }
        stop(taskID, handle: nil)
    }

    // MARK: - 捎话与停止

    private func notice(_ taskID: String, _ message: UserMessage, handle: EmitHandle) async {
        if deliver(taskID, message, handle: handle) { return }
        guard let past = ended[taskID] ?? history(taskID) else {
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: "没有这件任务的记录")
        }
        guard let runner = runners[past.kind] else {
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: "已经没有 \(past.kind) 这种干活 Agent")
        }
        guard let sessionID = past.sessionID else {
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: "它没开工过,没有可接的对话")
        }
        guard await runner.canResume(sessionID) else {
            let reason = "原来的会话记录读不出(可能已过 \(AgentSessions.retentionDays) 天保留期被清掉)"
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: reason)
        }
        // 读会话那一下让出过主线程:别的捎话可能已经把它叫起来了
        if deliver(taskID, message, handle: handle) { return }
        let task = WorkerTask(taskID: taskID, kind: past.kind, instruction: past.instruction, triggerSeq: handle.event.seq,
                              rootSeq: handle.event.rootSeq, round: past.round + 1, resumes: sessionID)
        waiting.append(Waiting(task: task, dispatch: handle, notices: [message]))
        emitRestart(task, handle: handle)
        pump()
    }

    /// 排队中、在跑的:捎话给它并返回 true;否则 false
    private func deliver(_ taskID: String, _ message: UserMessage, handle: EmitHandle) -> Bool {
        if let index = waiting.firstIndex(where: { $0.task.taskID == taskID }) {
            waiting[index].notices.append(message)
            return true
        }
        guard let run = running[taskID] else { return false }
        // 插队格是那次运行的会话长住的:经运行器往里放;放不进(收尾中、插队格已不再读)记下等结果发出后再处理
        if runners[run.task.kind]?.steer(taskID: taskID, message) != true { running[taskID]?.late.append((handle, .notice, message)) }
        return true
    }

    private func stop(_ taskID: String, handle: EmitHandle?) {
        if let index = waiting.firstIndex(where: { $0.task.taskID == taskID }) {
            let removed = waiting.remove(at: index)
            remember(removed.task, sessionID: removed.task.resumes)
            emitResult(removed.task, handle: removed.dispatch,
                       result: WorkerTaskResult(outcome: .failed(.stopped, detail: "还没开工就被停止"), journalID: removed.task.resumes,
                                                noticesRead: 0, noticesUnread: removed.notices.count),
                       stoppedByUser: handle == nil)
        } else if running[taskID] != nil {
            if let handle { running[taskID]?.late.append((handle, .stop, nil)) }
            running[taskID]?.run?.cancel()
        } else if let handle {
            emitUndelivered(taskID, handle: handle, of: .stop)
        }
    }

    // MARK: - MCP 出了问题(2026-12-21,ADR-0018)

    /// MCP 出了问题:挂了这个 server 的干活 Agent,正在跑的那几件往各自运行的插队格捎一句事实(哪个 server、
    /// 出了什么事、它的工具用不用得了),下一个步边界读到。一次运行里同一件(server、类别)只插一条;
    /// 排队的不附——它开工时自己的开工准备会现报一次,那时的事实才是新的;收尾中放不进的就算了,结果事件会带上
    func noteMCPProblem(_ problem: MCPProblem) {
        let key = "\(problem.server):\(problem.kind.rawValue)"
        for (taskID, run) in running {
            guard runners[run.task.kind]?.profile.mcpServers.contains(problem.server) == true else { continue }
            guard !run.steeredProblems.contains(key) else { continue }
            if runners[run.task.kind]?.steer(taskID: taskID, Self.systemProblemMessage(problem)) == true {
                running[taskID]?.steeredProblems.insert(key)
            }
        }
    }

    /// 系统插话的写法与主 Agent 同一个格式(`MainAgentInput.systemNotice`);干活 Agent 的账上,插队格里的都是插话
    private static func systemProblemMessage(_ problem: MCPProblem) -> UserMessage {
        UserMessage(id: "system-\(UUID().uuidString.prefix(8))",
                    content: [.text(TextBlock(text: MainAgentInput.systemNotice(
                        title: "MCP server「\(problem.server)」", text: problem.agentNotice)))],
                    source: .user)
    }

    // MARK: - 运行

    /// 按先后看排队的任务,有空位就起。
    private func pump() {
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
    }

    private func hasRoom(for profile: AgentProfile) -> Bool {
        let busy = running.values
        if busy.filter({ $0.profile.id == profile.id }).count >= profile.maxConcurrent { return false }
        return !(profile.usesScreen && screen.holder != nil)
    }

    private func start(_ item: Waiting, runner: WorkerAgentRunner) {
        let taskID = item.task.taskID
        running[taskID] = Running(task: item.task, dispatch: item.dispatch, profile: runner.profile)
        // 当场占上(不等运行器开工):同一趟队列里后面会动屏幕的就排着
        if runner.profile.usesScreen {
            _ = screen.claim(.init(id: taskID, label: WorkerAgentRunner.screenLabel(item.task)))
        }
        running[taskID]?.run = Task { @MainActor [weak self] in
            // 排队时附上的话由运行器在开工时放进这次运行的插队格:开工后第一个步边界读到
            let result = await runner.run(item.task, notices: item.notices) { progress in
                self?.emitProgress(item.task, progress, handle: item.dispatch)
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
        let settled = Self.withMCPFacts(result, facts: facts)
        // 停止到的时候已经在收尾、结果不是「已停止」:那次停止没送到;收尾时才到的捎话同样
        let stopped = if case .failed(.stopped, _) = settled.outcome { true } else { false }
        remember(run.task, sessionID: settled.journalID ?? run.task.resumes)
        emitResult(run.task, handle: run.dispatch, result: settled, stoppedByUser: stopped && run.stoppedByUser)
        screen.release(id: taskID)
        handleLate(taskID, run.late, stopped: stopped)
        pump()
    }

    /// 收尾时才到的:捎话接着开下一轮;这次是被停下的、或后面还跟着停止的,不再叫起来。停止没赶上的回「没送到」
    private func handleLate(_ taskID: String, _ late: [(handle: EmitHandle, of: Undelivered, message: UserMessage?)], stopped: Bool) {
        let revives = !stopped && !late.contains { $0.of == .stop }
        var messages: [(EmitHandle, UserMessage)] = []
        for item in late where !(item.of == .stop && stopped) {
            if revives, let message = item.message {
                messages.append((item.handle, message))
            } else {
                emitUndelivered(taskID, handle: item.handle, of: item.of)
            }
        }
        guard !messages.isEmpty else { return }
        Task { @MainActor [weak self] in
            for (handle, message) in messages { await self?.notice(taskID, message, handle: handle) }
        }
    }

    private func remember(_ task: WorkerTask, sessionID: String?) {
        ended[task.taskID] = Ended(kind: task.kind, sessionID: sessionID, round: task.round, instruction: task.instruction)
    }

    // MARK: - 交事件

    /// 结束的任务接着做:让卡从已结束回到「已派」
    private func emitRestart(_ task: WorkerTask, handle: EmitHandle) {
        let prefix = Self.eventIDPrefix(task.taskID, round: task.round)
        emitInOrder(task.taskID, handle: handle, SourceEvent(
            id: "\(prefix):restart", type: "task.progress", subject: task.taskID, summary: "接着做,第 \(task.round) 轮",
            body: .object(["phase": .string("restart"), "round": .number(Double(task.round))])))
    }

    private func emitProgress(_ task: WorkerTask, _ progress: WorkerTaskProgress, handle: EmitHandle) {
        let taskID = task.taskID
        let count = (progressCounts[taskID] ?? 0) + 1
        progressCounts[taskID] = count
        let (phase, summary, extra): (String, String, [String: JSON]) = switch progress {
        case .started(let journalID): ("start", "开工", journalID.map { ["journalID": .string($0)] } ?? [:])
        case .stepStarted(let tool, let detail, let callID):
            ("stepStart", "\(tool):\(detail)", ["tool": .string(tool), "detail": .string(detail), "callID": .string(callID)])
        case .step(let tool, let note, let callID, let detail, let ok):
            ("step", "\(tool):\(note)", ["tool": .string(tool), "note": .string(note), "callID": .string(callID),
                                         "detail": .string(detail), "ok": .bool(ok)])
        case .approvalPending: ("approvalPending", "等放行", [:])
        case .approvalSettled: ("approvalSettled", "放行已定", [:])
        }
        var body = extra
        body["phase"] = .string(phase)
        emitInOrder(taskID, handle: handle, SourceEvent(id: "\(Self.eventIDPrefix(taskID, round: task.round)):\(count)", type: "task.progress", subject: taskID,
                                                        summary: summary, body: .object(body)))
    }

    /// 停止的来源写进「已停止」结果的写法(主 Agent 的节点按它认用户手动停的)
    static let stoppedByUserValue = "user"

    private func emitResult(_ task: WorkerTask, handle: EmitHandle, result: WorkerTaskResult, stoppedByUser: Bool = false) {
        progressCounts[task.taskID] = nil
        emitInOrder(task.taskID, handle: handle,
                    Self.resultEvent(task.taskID, result: result, stoppedByUser: stoppedByUser, round: task.round))
    }

    /// reason:捎话接不上的原因;不给就是「任务已经结束」
    private func emitUndelivered(_ taskID: String, handle: EmitHandle, of what: Undelivered, reason: String? = nil) {
        let summary = (what == .stop ? "停止没送到:" : "捎话没送到:") + (reason ?? "任务已经结束")
        var body: [String: JSON] = ["of": .string(what.rawValue), "triggerSeq": .number(Double(handle.event.seq))]
        if let reason { body["reason"] = .string(reason) }
        emitInOrder(taskID, handle: handle, SourceEvent(
            id: "\(taskID):undelivered:\(handle.event.seq)", type: "task.undelivered", subject: taskID,
            summary: summary, body: .object(body)))
    }

    /// 同一件任务的事件排在上一条之后交回(交回是异步的,不排队就可能乱序,看板会套不上)
    private func emitInOrder(_ taskID: String, handle: EmitHandle, _ event: SourceEvent) {
        let previous = emitTails[taskID]?.task
        let token = UUID()
        let tail = Task { @MainActor [weak self] in
            await previous?.value
            await handle.emit(event)
            // 自己是这件任务最后排的一条才清掉队尾:后面又排了新的就留着
            if self?.emitTails[taskID]?.token == token { self?.emitTails[taskID] = nil }
        }
        emitTails[taskID] = (token, tail)
    }

    /// 等全部已排的事件交完(测试与退出前收尾用)
    func drainEmits() async {
        while let tail = emitTails.values.first?.task { await tail.value }
    }
}
