import AgentCore
import EventCore
import Foundation
import Session

/// 任务池交回的事件:进度、结果、没送到,同一件任务按先后交
extension WorkerAgentPool {
    // MARK: - 交事件

    /// 结束的任务接着做:让卡从已结束回到「已派」
    func emitRestart(_ task: WorkerTask, handle: EmitHandle) {
        let prefix = Self.eventIDPrefix(task.taskID, round: task.round)
        emitInOrder(task.taskID, handle: handle, SourceEvent(
            id: "\(prefix):restart", type: "task.progress", subject: task.taskID, summary: "接着做,第 \(task.round) 轮",
            body: .object(["phase": .string("restart"), "round": .number(Double(task.round))])))
    }

    func emitProgress(_ task: WorkerTask, _ progress: WorkerTaskProgress, handle: EmitHandle) {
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

    /// 派活事件记下了、路由表刚换过没投给干活 Agent:给那张卡补的结果
    static let unroutedResult = WorkerTaskResult(outcome: .failed(.stopped, detail: "路由表刚换过,没派到"), journalID: nil,
                                                 noticesRead: 0, noticesUnread: 0)

    func emitResult(_ task: WorkerTask, handle: EmitHandle, result: WorkerTaskResult, stoppedByUser: Bool = false) {
        progressCounts[task.taskID] = nil
        let event = Self.resultEvent(task.taskID, result: result, stoppedByUser: stoppedByUser, round: task.round)
        emitInOrder(task.taskID, handle: handle, addressed(event, to: resultRecipient(of: task.taskID)))
    }

    /// reason:捎话接不上的原因;不给就是「任务已经结束」
    /// by:没送到的那句是谁发的;不给就看句柄上那条事件
    /// 停止到的时候这件自己结束了、但停掉了它下面的几件:照实说,不写成没送到
    func emitUndelivered(_ taskID: String, handle: EmitHandle, of what: Undelivered, reason: String? = nil, by: String? = nil) {
        let stoppedBelow = what == .stop ? delegations.stoppedBelow.removeValue(forKey: handle.event.seq) ?? 0 : 0
        let summary = stoppedBelow > 0 ? "任务早已结束,停掉了它派出的 \(stoppedBelow) 件"
            : (what == .stop ? "停止没送到:" : "捎话没送到:") + (reason ?? "任务已经结束")
        var body: [String: JSON] = ["of": .string(what.rawValue), "triggerSeq": .number(Double(handle.event.seq))]
        if let reason { body["reason"] = .string(reason) }
        if stoppedBelow > 0 { body["stoppedBelow"] = .number(Double(stoppedBelow)) }
        let sender = by ?? AgentNotice.sender(of: handle.event)
        if sender != AgentProfile.mainID { body["by"] = .string(sender) }
        let event = SourceEvent(id: "\(taskID):undelivered:\(handle.event.seq)", type: "task.undelivered", subject: taskID,
                                summary: summary, body: .object(body))
        emitInOrder(taskID, handle: handle, addressed(event, to: undeliveredRecipient(of: taskID, sender: sender)))
    }

    /// 同一件任务的事件排在上一条之后交回(交回是异步的,不排队就可能乱序,看板会套不上)
    func emitInOrder(_ taskID: String, handle: EmitHandle, _ event: SourceEvent, asAppIfRefused: Bool = false) {
        let previous = emitTails[taskID]?.task
        let token = UUID()
        let tail = Task { @MainActor [weak self] in
            await previous?.value
            await self?.routeProbe?(event.type, false)
            let outcome = await handle.submit(event)
            var sent = outcome.recorded
            if asAppIfRefused, case .refused = outcome { sent = await handle.receive(event, from: BuiltinRoutes.appSource) }
            await self?.routeProbe?(event.type, true)
            await self?.checkTransit(event, sent: sent, handle: handle)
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
