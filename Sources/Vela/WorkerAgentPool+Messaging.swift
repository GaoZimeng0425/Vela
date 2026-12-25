import AgentCore
import EventCore
import Session
import SessionCore

/// 送到一件任务上的话:在排队的附上、在跑的插队、结束的接着做
extension WorkerAgentPool {
    // MARK: - 捎话与停止

    /// 在跑的任务派活那条的句柄(它捎话用它发)
    func dispatchHandle(of taskID: String) -> EmitHandle? { running[taskID]?.dispatch }

    /// 任务号对应哪种活;没这件任务为 nil
    func kind(of taskID: String) -> String? {
        running[taskID]?.task.kind ?? waiting.first { $0.task.taskID == taskID }?.task.kind
            ?? suspended[taskID]?.task.kind ?? ended[taskID]?.kind ?? history(taskID)?.kind
    }

    /// 在排队、在跑、或正在接上
    func isActive(_ taskID: String) -> Bool {
        running[taskID] != nil || reviving[taskID] != nil || suspended[taskID] != nil
            || waiting.contains { $0.task.taskID == taskID }
    }

    func notice(_ taskID: String, _ message: UserMessage, handle: EmitHandle) {
        let fromPeer = AgentNotice.sender(of: handle.event) != AgentProfile.mainID
        if !fromPeer { peerStreaks[taskID] = nil }
        // 在等结果的:这句话叫醒它接着做;别的任务叫的,照样数连续几次(两件都在等的任务能无限互叫)
        if suspended[taskID] != nil {
            if fromPeer {
                guard peerStreaks[taskID, default: 0] < Self.peerRevivalLimit else {
                    return emitUndelivered(taskID, handle: handle, of: .notice, reason: "被别的任务连续叫醒太多次")
                }
                peerStreaks[taskID, default: 0] += 1
            }
            return wake(taskID, [message])
        }
        if deliver(taskID, message, handle: handle) { return }
        if reviving[taskID] != nil {
            reviving[taskID]?.notices.append((handle, message))
            return
        }
        if fromPeer, let reason = peerHaltRefusal(taskID) ?? peerRevivalRefusal(taskID) {
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: reason)
        }
        guard let past = ended[taskID] ?? history(taskID) else {
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: "没有这件任务的记录")
        }
        guard let runner = runners[past.kind] else {
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: "已经没有 \(past.kind) 这种干活 Agent")
        }
        guard let sessionID = past.sessionID else {
            return emitUndelivered(taskID, handle: handle, of: .notice, reason: "它没开工过,没有可接的对话")
        }
        // 读会话要等:放到节点外面做,这当口主 Agent 的停止照样收得到(事件一到就收下、立即返回)
        reviving[taskID] = Revival()
        // 新的一轮从这里起算:上一轮的停止记号作废
        delegations.marks[taskID] = nil
        Task { @MainActor [weak self] in
            let readable = await runner.canResume(sessionID, taskID: taskID)
            self?.revive(taskID, first: (handle, message), readable: readable)
        }
    }

    /// 旧会话核对完:排下一轮。核对期间来了停止、或会话接不上的,这当口收的话都回「没送到」
    func revive(_ taskID: String, first: (handle: EmitHandle, message: UserMessage), readable: Bool) {
        let revival = reviving.removeValue(forKey: taskID) ?? Revival()
        let notices = [first] + revival.notices
        // 重读一遍:轮次以现在记的为准
        let past = ended[taskID] ?? history(taskID)
        let failure: String? = if !readable || past?.sessionID == nil {
            "原来的会话记录读不出(可能已过 \(AgentSessions.retentionDays) 天保留期被清掉)"
        } else if past.flatMap({ runners[$0.kind] }) == nil {
            "已经没有这种干活 Agent"
        } else {
            nil
        }
        guard failure == nil, !revival.stopped, let past, let sessionID = past.sessionID else {
            // 正在接上时来的停止:记下停过,之后别的任务叫不起来
            if revival.stopped, var last = past {
                last.halt = .stopped
                ended[taskID] = last
            }
            for item in notices { emitUndelivered(taskID, handle: item.handle, of: .notice, reason: failure ?? "已被停止") }
            // 本来就接不上:那条停止什么都没停下
            for stop in revival.stops {
                if failure != nil { emitUndelivered(taskID, handle: stop, of: .stop) }
                delegations.stoppedBelow[stop.event.seq] = nil
            }
            return resumeStranded()
        }
        let task = WorkerTask(taskID: taskID, kind: past.kind, instruction: past.instruction, triggerSeq: first.handle.event.seq,
                              rootSeq: first.handle.event.rootSeq, round: past.round + 1, resumes: sessionID)
        rebindApprovals(task, from: AgentNotice.sender(of: first.handle.event))
        waiting.append(Waiting(task: task, dispatch: first.handle, notices: notices.map(\.message)))
        let peersOnly = notices.allSatisfy { AgentNotice.sender(of: $0.handle.event) != AgentProfile.mainID }
        peerStreaks[taskID] = peersOnly ? peerStreaks[taskID, default: 0] + 1 : nil
        emitRestart(task, handle: first.handle)
        pump()
    }

    /// 又开一轮的按第一条捎话是谁发的换同意记忆:主 Agent 用当前这场,别的任务用它那份,认不出就不动
    private func rebindApprovals(_ task: WorkerTask, from sender: String?) {
        guard let book = runners[task.kind]?.conversations, let sender else { return }
        if sender == AgentProfile.mainID {
            book.bind(task.taskID, to: book.current)
        } else if kind(of: sender) != nil {
            book.bind(task.taskID, to: book.approvals(for: sender))
        }
    }

    /// 排队中、在跑的:捎话给它并返回 true;否则 false
    func deliver(_ taskID: String, _ message: UserMessage, handle: EmitHandle) -> Bool {
        if let index = waiting.firstIndex(where: { $0.task.taskID == taskID }) {
            waiting[index].notices.append(message)
            return true
        }
        guard let run = running[taskID] else { return false }
        if run.started {
            steer(taskID, message, handle: handle)
        } else {
            running[taskID]?.unstarted.append((handle, message))
        }
        return true
    }

    /// 插队格是那次运行的会话长住的:经运行器往里放;放不进(收尾中、插队格已不再读)记下等结果发出后再处理
    func steer(_ taskID: String, _ message: UserMessage, handle: EmitHandle) {
        guard let run = running[taskID] else { return }
        if runners[run.task.kind]?.steer(taskID: taskID, message) != true { running[taskID]?.late.append((handle, .notice, message)) }
    }

    /// 会话打开了:开工前攒下的话按先后放进插队格
    func flushUnstarted(_ taskID: String) {
        guard let items = running[taskID]?.unstarted else { return }
        running[taskID]?.started = true
        running[taskID]?.unstarted = []
        for item in items { steer(taskID, item.message, handle: item.handle) }
    }
}
