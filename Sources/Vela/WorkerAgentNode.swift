import Foundation
import AgentCore
import EventCore
import Session
import TaskBoard

/// 干活 Agent 的节点适配器(ADR-0024 4.2 第 5 条):一种活一个节点(id = 任务类型),都交给同一个 WorkerAgentPool。
/// 事件一到就收下、立即返回——任务事件排进池子,捎话与停止当场按任务号处理;
/// 适配器要是占着事件等运行结束,捎话与停止就会压在后面,等任务跑完才被读到。
struct WorkerAgentNode: EventNode {
    let id: String
    let pool: WorkerAgentPool

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        try await pool.receive(event, emit: emit, node: id)
    }
}

/// 收下时套不上的投递:抛给 hub,这条记「出错」带原因,接着取下一条(ADR-0023 第 10 节第 3 条)
struct WorkerDeliveryRejected: Error, CustomStringConvertible {
    let description: String
    /// 启动界线以下的待取投递(上次进程留下的):不接着做,没跑完的任务由组装根补发失败(ADR-0023 第 10 节第 5 条)
    static let discardedOnRestart = WorkerDeliveryRejected(description: "进程重启时丢弃")
}

/// 全部干活 Agent 的运行与排队(ADR-0024 4.2 第 5、8、9 条):
/// - 任务事件:有空位就起一次运行,没空位排队(先来后到);空位 = 这种活没到并发上限,且会动键鼠的活全机同一时刻只跑一件;
/// - 捎话:在跑的放进那次运行的插队格;排队中的附在任务上,开工后第一个步边界读到;已经结束的回一条 task.undelivered;
/// - 停止:在跑的取消那次运行(交「已停止」的失败);排队中的拿掉、自己发同样的失败,不起运行;已经结束的回「没送到」;
/// - 运行中的进度与结果都经那条任务事件的产出句柄交回(深度、根序号由 hub 推算),同一件任务的事件按先后交。
/// 放话、停止与运行结束都在主线程上依次发生,不会两头同时发生;运行收尾时插队格已关、结果还没发出的那一小段里到的
/// 捎话与停止,等结果发出之后再回「没送到」——看板要求「没送到」落在已结束的卡上。
@MainActor
final class WorkerAgentPool {
    private struct Waiting {
        let task: WorkerTask
        let dispatch: EmitHandle
        var notices: [InboxMessage] = []
    }

    private struct Running {
        let task: WorkerTask
        let dispatch: EmitHandle
        let profile: AgentProfile
        let inbox: AgentInbox
        var run: Task<Void, Never>?
        /// 收尾时才到、等结果发出后再回「没送到」的捎话与停止
        var late: [(handle: EmitHandle, of: Undelivered)] = []
    }

    /// 没送到的是什么
    enum Undelivered: String {
        case notice, stop
    }

    private let runners: [String: WorkerAgentRunner]
    /// 本次打开日志库时的启动界线:不大于它的投递是上次进程留下的
    private let startupBoundary: Int
    private var waiting: [Waiting] = []
    private var running: [String: Running] = [:]
    /// 每件任务交事件的队尾(同一件任务的事件按先后交回 hub)
    private var emitTails: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// 每件任务已发的进度条数(进度事件的 id = 任务号:序号)
    private var progressCounts: [String: Int] = [:]
    /// 测试用闸门:一次运行交回结果之后、池子发结果之前调(插队格已关、结果还没发出的那一小段)
    private let afterRunReturned: (@MainActor (String) async -> Void)?

    init(runners: [WorkerAgentRunner], startupBoundary: Int,
         afterRunReturned: (@MainActor (String) async -> Void)? = nil) {
        self.runners = Dictionary(uniqueKeysWithValues: runners.map { ($0.profile.id, $0) })
        self.startupBoundary = startupBoundary
        self.afterRunReturned = afterRunReturned
    }

    /// 在跑的任务号(观测与测试用)
    var runningTaskIDs: [String] { running.keys.sorted() }
    /// 排队中的任务号,按先后
    var waitingTaskIDs: [String] { waiting.map(\.task.taskID) }

    // MARK: - 收事件

    func receive(_ event: SubscriberEvent, emit: EmitHandle, node: String) throws {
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
            let task = WorkerTask(taskID: taskID, kind: kind, instruction: instruction,
                                  triggerSeq: event.seq, rootSeq: event.rootSeq)
            waiting.append(Waiting(task: task, dispatch: emit))
            pump()
        case .notice(let kind) where kind == node:
            let text: String
            if case .object(let body) = event.body, case .string(let said)? = body["text"] { text = said } else { text = event.summary }
            notice(taskID, WorkerAgentRunner.noticeMessage(id: "event:\(event.seq)", text: text), handle: emit)
        case .stop(let kind) where kind == node:
            stop(taskID, handle: emit)
        default:
            throw WorkerDeliveryRejected(description: "节点 \(node) 不收「\(event.type)」")
        }
    }

    /// 套不上的派活:交「出错」的失败,再把这条投递记「出错」
    private func refuse(_ taskID: String, handle: EmitHandle, detail: String) throws {
        emitResult(taskID, handle: handle, result: WorkerTaskResult(outcome: .failed(.error, detail: detail), journalID: nil,
                                                                    noticesRead: 0, noticesUnread: 0))
        throw WorkerDeliveryRejected(description: detail)
    }

    /// 任务卡上的停止按钮(手动操作,不经事件,4.2 第 8 条):在跑的取消、排队中的拿掉并发「已停止」;已结束的什么都不做。
    func stopFromCard(taskID: String) {
        stop(taskID, handle: nil)
    }

    // MARK: - 捎话与停止

    private func notice(_ taskID: String, _ message: InboxMessage, handle: EmitHandle) {
        if let index = waiting.firstIndex(where: { $0.task.taskID == taskID }) {
            waiting[index].notices.append(message)
        } else if let run = running[taskID] {
            if !run.inbox.steer(message) { running[taskID]?.late.append((handle, .notice)) }
        } else {
            emitUndelivered(taskID, handle: handle, of: .notice)
        }
    }

    private func stop(_ taskID: String, handle: EmitHandle?) {
        if let index = waiting.firstIndex(where: { $0.task.taskID == taskID }) {
            let removed = waiting.remove(at: index)
            emitResult(removed.task.taskID, handle: removed.dispatch,
                       result: WorkerTaskResult(outcome: .failed(.stopped, detail: "还没开工就被停止"), journalID: nil,
                                                noticesRead: 0, noticesUnread: removed.notices.count))
        } else if running[taskID] != nil {
            if let handle { running[taskID]?.late.append((handle, .stop)) }
            running[taskID]?.run?.cancel()
        } else if let handle {
            emitUndelivered(taskID, handle: handle, of: .stop)
        }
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
        return !(profile.usesScreen && busy.contains { $0.profile.usesScreen })
    }

    private func start(_ item: Waiting, runner: WorkerAgentRunner) {
        let inbox = AgentInbox()
        for message in item.notices { inbox.steer(message) }  // 排队时附上的话:开工后第一个步边界读到
        let taskID = item.task.taskID
        running[taskID] = Running(task: item.task, dispatch: item.dispatch, profile: runner.profile, inbox: inbox)
        running[taskID]?.run = Task { @MainActor [weak self] in
            let result = await runner.run(item.task, inbox: inbox) { progress in
                self?.emitProgress(taskID, progress, handle: item.dispatch)
            }
            await self?.afterRunReturned?(taskID)
            self?.finish(taskID, result)
        }
    }

    private func finish(_ taskID: String, _ result: WorkerTaskResult) {
        guard let run = running.removeValue(forKey: taskID) else { return }
        emitResult(taskID, handle: run.dispatch, result: result)
        // 停止到的时候已经在收尾、结果不是「已停止」:那次停止没送到;收尾时才到的捎话同样
        let stopped = if case .failed(.stopped, _) = result.outcome { true } else { false }
        for late in run.late where !(late.of == .stop && stopped) {
            emitUndelivered(taskID, handle: late.handle, of: late.of)
        }
        pump()
    }

    // MARK: - 交事件

    private func emitProgress(_ taskID: String, _ progress: WorkerTaskProgress, handle: EmitHandle) {
        let count = (progressCounts[taskID] ?? 0) + 1
        progressCounts[taskID] = count
        let (phase, summary, extra): (String, String, [String: JSON]) = switch progress {
        case .started(let journalID): ("start", "开工", journalID.map { ["journalID": .string($0)] } ?? [:])
        case .step(let tool, let note, let callID):
            ("step", "\(tool):\(note)", ["tool": .string(tool), "note": .string(note), "callID": .string(callID)])
        case .approvalPending: ("approvalPending", "等放行", [:])
        case .approvalSettled: ("approvalSettled", "放行已定", [:])
        }
        var body = extra
        body["phase"] = .string(phase)
        emitInOrder(taskID, handle: handle, SourceEvent(id: "\(taskID):\(count)", type: "task.progress", subject: taskID,
                                                        summary: summary, body: .object(body)))
    }

    private func emitResult(_ taskID: String, handle: EmitHandle, result: WorkerTaskResult) {
        var body: [String: JSON] = [
            "noticesRead": .number(Double(result.noticesRead)),
            "noticesUnread": .number(Double(result.noticesUnread)),
        ]
        if let journalID = result.journalID { body["journalID"] = .string(journalID) }
        let event: SourceEvent
        switch result.outcome {
        case .completed(let conclusion):
            body["conclusion"] = .string(conclusion)
            event = SourceEvent(id: "\(taskID):completed", type: "task.completed", subject: taskID,
                                summary: String(conclusion.prefix(80)), body: .object(body))
        case .failed(let failure, let detail):
            body["reason"] = .string(failure.rawValue)
            if let detail { body["detail"] = .string(detail) }
            event = SourceEvent(id: "\(taskID):failed", type: "task.failed", subject: taskID,
                                summary: detail.map { String($0.prefix(80)) } ?? failure.rawValue, body: .object(body))
        }
        progressCounts[taskID] = nil
        emitInOrder(taskID, handle: handle, event)
    }

    private func emitUndelivered(_ taskID: String, handle: EmitHandle, of what: Undelivered) {
        let summary = what == .stop ? "停止没送到:任务已经结束" : "捎话没送到:任务已经结束"
        emitInOrder(taskID, handle: handle, SourceEvent(
            id: "\(taskID):undelivered:\(handle.event.seq)", type: "task.undelivered", subject: taskID,
            summary: summary, body: .object(["of": .string(what.rawValue), "triggerSeq": .number(Double(handle.event.seq))])))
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
