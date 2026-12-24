import AgentCore
import EventCore
import Foundation
import Session
import SessionCore

/// 干活 Agent 派活(ADR-0044):派、停、等结果、结果回给谁
extension WorkerAgentPool {
    /// 同一条链派到这么多件时提醒用户一次,不拦
    static let chainReminderCount = 20
    /// 同一件任务发一模一样的派活或捎话,最多这么多次
    static let identicalSendLimit = 3
    /// 子任务结果那条消息的 id 前缀(运行器不把它算进「捎话读到几条」)
    static let resultMessagePrefix = WorkerAgentRunner.resultMessagePrefix

    // MARK: - 派与停(工具调用)

    func dispatch(from parent: String, kind: String?, instruction: String?) async -> ToolResult {
        let kinds = dispatchKinds()
        guard let kind, kinds.contains(where: { $0.id == kind }) else {
            return .failure("没有「\(kind ?? "")」这种活;能派的:\(kinds.map(\.id).joined(separator: "、"))")
        }
        guard let instruction else { return .failure("缺 instruction(任务说明)") }
        guard let handle = dispatchHandle(of: parent), !isStopping(parent) else { return .failure("现在派不了(这一次运行正在收场)") }
        if let refusal = repeatRefusal(parent, "派:\(kind)\n\(instruction)") { return .failure(refusal) }
        let type = "task.\(kind)"
        guard await handle.canDeliver(type: type, to: kind), await resultsReturn(from: kind, handle: handle) else {
            return .failure("没有派出去:路由表里没有这条(\(type) → \(kind),以及结果回到 \(handle.nodeID))")
        }
        guard let child = freshTaskID() else { return .failure("发不出不重复的任务号,稍后再试") }
        delegations.adopt(child, kind: kind, by: parent)
        let event = SourceEvent(id: "\(child):dispatch", type: type, subject: child, summary: String(instruction.prefix(80)),
                                body: .object(["instruction": .string(instruction), "by": .string(parent)]))
        guard await handle.emit(event) != nil else {
            delegations.disown(child)
            return .failure("任务没有发出去(事件没记下)")
        }
        afterDispatch?(child)
        return .success(TaskDispatchReceipt.render(
            taskID: child, kind: kind, note: "派完就收口说一句在等什么:说完就让出,结果会叫醒你,不要轮询,也不要自己重做。"))
    }

    /// 只停得了自己派出的及其下级
    func stopTask(from parent: String, target: String) async -> ToolResult {
        guard delegations.isDescendant(target, of: parent), let kind = kind(of: target) ?? delegations.unarrivedKinds[target] else {
            return .failure("只能停自己派出的任务及其下级;\(target) 不是")
        }
        guard let handle = dispatchHandle(of: parent) else { return .failure("现在发不了事件(这一次运行已经结束)") }
        let type = "task.\(kind).stop"
        guard await handle.canDeliver(type: type, to: kind) else { return .failure("没有发出去:路由表里没有这条(\(type) → \(kind))") }
        delegations.stoppedByParent.insert(target)
        let event = SourceEvent(id: "\(target):stop:\(UUID().uuidString.prefix(8))", type: type, subject: target,
                                summary: "已发出停止:任务 \(target)", body: .object(["by": .string(parent)]))
        guard await handle.emit(event) != nil else { return .failure("没有发出去(事件没记下)") }
        return .success("已发出停止:任务 \(target)")
    }

    func repeatRefusal(_ taskID: String, _ key: String) -> String? {
        let count = delegations.repeats[taskID, default: [:]][key, default: 0]
        guard count < Self.identicalSendLimit else {
            return "一模一样的派活或捎话这件任务已经发过 \(count) 次,不再发;换个做法,或收口说明卡在哪"
        }
        delegations.repeats[taskID, default: [:]][key] = count + 1
        return nil
    }

    private func isStopping(_ taskID: String) -> Bool {
        guard let run = running[taskID] else { return false }
        return run.stoppedByUser || run.cascaded || run.late.contains { $0.of == .stop }
    }

    private func resultsReturn(from kind: String, handle: EmitHandle) async -> Bool {
        for type in ["task.completed", "task.failed"] {
            guard await handle.delivers(type: type, from: kind, to: handle.nodeID) else { return false }
        }
        return true
    }

    private func freshTaskID() -> String? {
        for _ in 0..<8 {
            let id = makeTaskID()
            if TaskDispatchReceipt.isWellFormedTaskID(id), delegations.parents[id] == nil, kind(of: id) == nil { return id }
        }
        return nil
    }

    // MARK: - 等结果

    /// 还有几样没回来:下级在途(没送到、在排队、在跑、在等)、捎给下级的话在路上、发给它的结果在路上
    func outstanding(_ parent: String) -> Int {
        let children = delegations.children[parent, default: []].filter {
            delegations.unarrived.contains($0) || isActive($0) || delegations.noticesInTransit[$0, default: 0] > 0
        }
        return children.count + delegations.resultsInTransit[parent, default: 0]
    }

    /// 派过活的任务说完了:有没读的就接着开一轮,还有没回来的就等;都不是返回 false(照常交结果)
    func holdBack(_ run: Running, result: WorkerTaskResult, mail: [UserMessage]) -> Bool {
        let taskID = run.task.taskID
        let pending = outstanding(taskID)
        guard !mail.isEmpty || pending > 0 else { return false }
        screen.release(id: taskID)
        suspended[taskID] = SuspendedTask(task: run.task, dispatch: run.dispatch, result: result)
        if mail.isEmpty {
            let note = "在等 \(pending) 件"
            emitProgress(run.task, .step(tool: TaskDispatchReceipt.toolName, note: note, callID: "wait-\(UUID().uuidString.prefix(8))",
                                         detail: note, ok: true), handle: run.dispatch)
            pump()
        } else {
            wake(taskID, mail)
        }
        return true
    }

    /// 等着的任务有话或结果到了:排进队,接着同一轮
    func wake(_ taskID: String, _ mail: [UserMessage]) {
        guard let held = suspended.removeValue(forKey: taskID) else { return }
        waiting.append(Waiting(task: held.task.continuing(in: held.result.journalID), dispatch: held.dispatch, notices: mail,
                               continuation: true))
        pump()
    }

    /// 等着的任务再没有什么可等的了(下级是它自己停掉的,之类):交它最后那份结果
    func settle(_ taskID: String) {
        guard let held = suspended[taskID], outstanding(taskID) == 0 else { return }
        suspended[taskID] = nil
        delegations.delivered[taskID] = nil
        remember(held.task, sessionID: held.result.journalID, halt: nil)
        emitResult(held.task, handle: held.dispatch, result: held.result)
    }

    // MARK: - 结果回给谁

    /// 还没结束(在跑、排队、在等)
    private func isOpen(_ taskID: String) -> Bool {
        running[taskID] != nil || suspended[taskID] != nil || waiting.contains { $0.task.taskID == taskID }
    }

    /// 沿派活链往上最近一个还没结束的;没有就是主 Agent(nil)
    private func openAncestor(of taskID: String) -> String? {
        var current = delegations.parents[taskID]
        while let next = current {
            if isOpen(next) { return next }
            current = delegations.parents[next]
        }
        return nil
    }

    /// 写上收件的任务(`to` / `toKind`,程序写)并记一笔在路上;收件人是主 Agent 的原样
    func addressed(_ event: SourceEvent, to recipient: String?) -> SourceEvent {
        guard let recipient, let kind = kind(of: recipient), case .object(var body) = event.body else { return event }
        delegations.resultsInTransit[recipient, default: 0] += 1
        body["to"] = .string(recipient)
        body["toKind"] = .string(kind)
        return SourceEvent(id: event.id, type: event.type, subject: event.subject, summary: event.summary, body: .object(body))
    }

    /// 结果事件的收件人:连带停下的谁也不叫醒
    func resultRecipient(of taskID: String) -> String? {
        delegations.cascaded.remove(taskID) != nil ? nil : openAncestor(of: taskID)
    }

    /// 「没送到」:发话的就是派活方时回给它,否则照旧给主 Agent
    func undeliveredRecipient(of taskID: String, sender: String) -> String? {
        delegations.parents[taskID] == sender && isOpen(sender) ? sender : nil
    }

    /// 发给某件任务的事件没交成:别让它一直等
    func transitFailed(_ event: SourceEvent) {
        guard case .object(let body) = event.body, case .string(let recipient)? = body["to"] else { return }
        arrived(recipient)
        settle(recipient)
    }

    private func arrived(_ recipient: String) {
        let left = delegations.resultsInTransit[recipient, default: 0] - 1
        delegations.resultsInTransit[recipient] = left > 0 ? left : nil
    }

    /// 干活 Agent 节点收到结果三类:不是发给本节点任务的不读
    func receiveResult(_ event: SubscriberEvent, emit: EmitHandle, node: String) {
        guard case .object(let body) = event.body, case .string(let recipient)? = body["to"],
              case .string(let kind)? = body["toKind"], kind == node else { return }
        // 上次进程留下的:收件的任务已经断了,往上交
        guard event.seq > startupBoundary else { return forward(event, emit: emit, past: recipient) }
        arrived(recipient)
        guard isOpen(recipient) else { return forward(event, emit: emit, past: recipient) }
        guard let message = resultMessage(event) else { return settle(recipient) }
        delegations.delivered[recipient, default: [:]][message.id] = (event, emit)
        if suspended[recipient] != nil {
            wake(recipient, [message])
        } else if !deliver(recipient, message, handle: emit) {
            forward(event, emit: emit, past: recipient)
        }
    }

    /// 和主 Agent 读结果同一个写法(标成资料、行首〔转义);派活方自己停的那件不用再说
    private func resultMessage(_ event: SubscriberEvent) -> UserMessage? {
        let taskID = event.subject ?? "?"
        let fields = MainAgentPort.fields(event.body)
        let stoppedBySelf = event.type == "task.failed" && fields["reason"] == "stopped"
            && delegations.stoppedByParent.remove(taskID) != nil
        guard !stoppedBySelf else { return nil }
        let (title, text) = MainAgentPort.result(event, fields) ?? ("任务 \(taskID) 已停止", "它被停掉了,没有结果")
        return UserMessage(id: "\(Self.resultMessagePrefix)\(event.seq)",
                           content: [.text(TextBlock(text: EventInputLabel.render(source: .task, title: title, body: text)))],
                           source: .user)
    }

    /// 收件的任务收场了:沿派活链往上再交一次(看板不认带 `forwarded` 的,不重复记账)
    private func forward(_ event: SubscriberEvent, emit: EmitHandle, past recipient: String) {
        guard case .object(var body) = event.body else { return }
        body["to"] = nil
        body["toKind"] = nil
        body["forwarded"] = .bool(true)
        let copy = SourceEvent(id: "\(event.subject ?? "?"):forward:\(event.seq)", type: event.type, subject: event.subject,
                               summary: event.summary, body: .object(body))
        emitInOrder(event.subject ?? recipient, handle: emit, addressed(copy, to: openAncestor(of: recipient)))
    }

    /// 派活方收场时还没读到的子结果:往上交
    func forwardUnread(_ taskID: String, _ messages: [UserMessage]) {
        let delivered = delegations.delivered.removeValue(forKey: taskID) ?? [:]
        for message in messages {
            guard let item = delivered[message.id] else { continue }
            forward(item.event, emit: item.emit, past: taskID)
        }
    }

    // MARK: - 收到派活与连带停止

    /// 一件派活送到了:记链长;派活方在它送到前就停了的,返回 true 与是不是用户点的
    func noteArrival(_ taskID: String, rootSeq: Int) -> Bool? {
        delegations.unarrived.remove(taskID)
        delegations.unarrivedKinds[taskID] = nil
        delegations.chains[rootSeq, default: 0] += 1
        if delegations.chains[rootSeq] == Self.chainReminderCount { onLongChain?(Self.chainReminderCount) }
        return delegations.stoppedBeforeArrival.removeValue(forKey: taskID)
    }

    func stopDescendants(of taskID: String) {
        for child in delegations.children[taskID, default: []] { stop(child, handle: nil, cascaded: true) }
    }
}
