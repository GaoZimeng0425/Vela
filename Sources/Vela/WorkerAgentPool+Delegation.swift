import AgentCore
import EventCore
import Foundation
import Session
import SessionCore
import TaskBoard

/// 干活 Agent 派活(ADR-0044):派、停、等结果、结果回给谁
extension WorkerAgentPool {
    /// 同一条链派到这么多件时提醒用户一次,不拦
    static let chainReminderCount = 20
    /// 同一件任务发一模一样的派活或捎话,最多这么多次
    static let identicalSendLimit = 3
    /// 子任务结果那条消息的 id 前缀(运行器不把它算进「捎话读到几条」)
    static let resultMessagePrefix = WorkerAgentRunner.resultMessagePrefix

    // MARK: - 派与停(工具调用)

    func dispatch(from parent: String, kind: String?, instruction: String?, folder: String? = nil) async -> ToolResult {
        let kinds = dispatchKinds()
        guard let kind, kinds.contains(where: { $0.id == kind }) else {
            return .failure("没有「\(kind ?? "")」这种活;能派的:\(kinds.map(\.id).joined(separator: "、"))")
        }
        guard let instruction else { return .failure("缺 instruction(任务说明)") }
        let place: [String: JSON]
        switch ExternalFolder.body(folder, kind: kind) {
        case .failure(let problem): return .failure(problem.message)
        case .success(let fields): place = fields
        }
        guard let handle = dispatchHandle(of: parent), !isStopping(parent) else { return .failure("现在派不了(这一次运行正在收场)") }
        if let refusal = repeatRefusal(parent, "派:\(kind)\n\(folder ?? "")\n\(instruction)") { return .failure(refusal) }
        let type = "task.\(kind)"
        guard await handle.canDeliver(type: type, to: kind), await resultsReturn(from: kind, handle: handle) else {
            return .failure("没有派出去:路由表里没有这条(\(type) → \(kind),以及结果回到 \(handle.nodeID))")
        }
        guard let child = freshTaskID() else { return .failure("发不出不重复的任务号,稍后再试") }
        // 查路由那两下是等过的,这当口派活方可能被停了或已经收场。从这里到记下级之间不能再有 await:
        // 记下之后来的停止,连带停会找到这件下级
        guard dispatchHandle(of: parent) != nil, !isStopping(parent) else { return .failure("现在派不了(这一次运行正在收场)") }
        delegations.adopt(child, kind: kind, by: parent)
        let book = runners[kind]?.conversations // 下级沿用派它的那件任务的同意记忆
        book.map { $0.bind(child, to: $0.approvals(for: parent)) }
        let event = SourceEvent(id: "\(child):dispatch", type: type, subject: child, summary: String(instruction.prefix(80)),
                                body: .object(place.merging(["instruction": .string(instruction), "by": .string(parent)]) { $1 }))
        await routeProbe?(event.type, false)
        let sent = await handle.emit(event)
        await routeProbe?(event.type, true)
        guard let sent else {
            delegations.disown(child)
            book?.unbind(child)
            return .failure("任务没有发出去(事件没记下)")
        }
        guard await handle.wasRouted(sent, to: kind) else {
            // 记下了、没投给干活 Agent:卡已经建了,补一条「已停止」,不留在「已派」;派活方也不等它
            delegations.disown(child)
            book?.unbind(child)
            emitInOrder(child, handle: handle, Self.resultEvent(child, result: Self.unroutedResult))
            return .failure("没有派出去:路由表刚换过,这条送不到 \(kind)")
        }
        afterDispatch?(child)
        return .success(TaskDispatchReceipt.render(
            taskID: child, kind: kind,
            note: (["派完就收口说一句在等什么:说完就让出,结果会叫醒你,不要轮询,也不要自己重做。", lockNote(kind: kind)]
                .compactMap { $0 }).joined(separator: "\n")))
    }

    /// 只停得了自己派出的及其下级
    func stopTask(from parent: String, target: String) async -> ToolResult {
        guard descendants(of: parent).contains(target), let kind = kind(of: target) ?? delegations.unarrivedKinds[target] else {
            return .failure("只能停自己派出的任务及其下级;\(target) 不是")
        }
        guard let handle = dispatchHandle(of: parent) else { return .failure("现在发不了事件(这一次运行已经结束)") }
        let type = "task.\(kind).stop"
        guard await handle.canDeliver(type: type, to: kind) else { return .failure("没有发出去:路由表里没有这条(\(type) → \(kind))") }
        let event = SourceEvent(id: "\(target):stop:\(UUID().uuidString.prefix(8))", type: type, subject: target,
                                summary: "已发出停止:任务 \(target)", body: .object(["by": .string(parent)]))
        // 只记自己直接派的:停的是孙子时,等着它的那件中间任务并不知道,得告诉它
        if delegations.parents[target] == parent { delegations.marks[target, default: RoundMarks()].stoppedByParent = true }
        await routeProbe?(event.type, false)
        let sent = await handle.emit(event)
        await routeProbe?(event.type, true)
        guard let sent, await handle.wasRouted(sent, to: kind) else {
            delegations.marks[target]?.stoppedByParent = false
            return .failure(sent == nil ? "没有发出去(事件没记下)" : "没有发出去:路由表刚换过,这条停不到 \(kind)")
        }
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
            + delegations.questions[parent, default: []].count
    }

    /// 派过活的任务说完了:有没读的就接着开一轮,还有没回来的就等;都不是返回 false(照常交结果)
    func holdBack(_ run: Running, result: WorkerTaskResult, mail: [UserMessage]) -> Bool {
        let taskID = run.task.taskID
        let pending = outstanding(taskID)
        guard !mail.isEmpty || pending > 0 else { return false }
        // 放屏幕会当场转一遍队列:先记成在等,手上有话的先排进队,不然会被当成没人可等
        suspended[taskID] = SuspendedTask(task: run.task, dispatch: run.dispatch, result: result)
        if !mail.isEmpty {
            wake(taskID, mail)
            screen.release(id: taskID)
        } else {
            screen.release(id: taskID)
            let note = "在等 \(pending) 件"
            let callID = ToolActivity.waitCallPrefix + String(UUID().uuidString.prefix(8))
            emitProgress(run.task, .step(tool: TaskDispatchReceipt.toolName, note: note, callID: callID,
                                         detail: note, ok: true), handle: run.dispatch)
        }
        pump()
        return true
    }

    /// 等着的任务有话或结果到了:排进队,接着同一轮
    func wake(_ taskID: String, _ mail: [UserMessage]) {
        guard let held = suspended.removeValue(forKey: taskID) else { return }
        waiting.append(Waiting(task: held.task.continuing(in: held.result.journalID), dispatch: held.dispatch, notices: mail,
                               continuation: true))
        pump()
    }

    /// 兜底:在等的任务名下已经没有一件还没结束的(接着做没接上、又被停了之类,没有结果会来),叫起来接着做
    func resumeStranded() {
        for taskID in suspended.keys.sorted() where outstanding(taskID) == 0 {
            let text = EventInputLabel.render(source: .task, title: "派出去的任务都结束了", body: "没有新的结果要读,接着做完手上的事")
            wake(taskID, [UserMessage(id: "\(Self.resultMessagePrefix)stranded-\(UUID().uuidString.prefix(8))",
                                      content: [.text(TextBlock(text: text))], source: .user)])
        }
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
        delegations.marks[taskID]?.cascaded == true ? nil : openAncestor(of: taskID)
    }

    /// 「没送到」:发话的就是派活方时回给它,否则照旧给主 Agent
    func undeliveredRecipient(of taskID: String, sender: String) -> String? {
        delegations.parents[taskID] == sender && isOpen(sender) ? sender : nil
    }

    /// 交出去之后核一遍有没有投给收件任务的节点(看记下的投递,投给谁在落库那一刻就定了;重载后那种 agent 可能没了):
    /// 没投出去、此刻路由是通的,直接交给它;路由也不通的往上走(最后到主 Agent),收件任务读到一句「送不回来」接着做
    func checkTransit(_ event: SourceEvent, sent: SubscriberEvent?, handle: EmitHandle) async {
        guard let address = ResultAddress(event.body) else { return }
        if let sent, runners[address.kind] != nil, await handle.wasRouted(sent, to: address.kind) { return }
        let reachable = await handle.canDeliver(type: event.type, to: address.kind) && runners[address.kind] != nil
        arrived(address.taskID)
        guard !reachable else { return hand(event, emit: handle, to: address.taskID) }
        forward(event, emit: handle, past: address.taskID)
        let title = "任务 \(event.subject ?? "?") 的结果送不回来"
        let text = EventInputLabel.render(source: .task, title: title, body: "已交给上一级,接着做手上的事")
        push(UserMessage(id: "\(Self.resultMessagePrefix)lost-\(event.id)", content: [.text(TextBlock(text: text))], source: .user),
             to: address.taskID, emit: handle)
    }

    /// 交给还开着的任务;在等的叫起来。收场了、正在被停的返回 false
    @discardableResult
    private func push(_ message: UserMessage, to recipient: String, emit: EmitHandle) -> Bool {
        guard isOpen(recipient), !isStopping(recipient) else { return false }
        if suspended[recipient] != nil {
            wake(recipient, [message])
            return true
        }
        return deliver(recipient, message, handle: emit)
    }

    /// 派活方自己停的那件收场了:不用告诉它;它在等而且没别的可等,就交它最后那份结果
    private func silenced(_ event: SourceEvent, for recipient: String) -> Bool {
        guard let taskID = event.subject, delegations.marks[taskID]?.stoppedByParent == true else { return false }
        let fields = MainAgentPort.fields(event.body)
        guard event.type == "task.failed", fields["reason"] == "stopped", fields["stoppedBy"] == nil else { return false }
        settle(recipient)
        return true
    }

    private func settle(_ taskID: String) {
        guard let held = suspended[taskID], outstanding(taskID) == 0 else { return }
        suspended[taskID] = nil
        delegations.delivered[taskID] = nil
        remember(held.task, sessionID: held.result.journalID, halt: nil)
        emitResult(held.task, handle: held.dispatch, result: held.result)
        pump()
    }

    private func arrived(_ recipient: String) {
        let left = delegations.resultsInTransit[recipient, default: 0] - 1
        delegations.resultsInTransit[recipient] = left > 0 ? left : nil
    }

    /// 干活 Agent 节点收到结果三类:不是发给本节点任务的不读
    func receiveResult(_ event: SubscriberEvent, emit: EmitHandle, node: String) {
        guard let address = ResultAddress(event.body), address.kind == node else { return }
        let source = SourceEvent(id: "\(event.seq)", type: event.type, subject: event.subject, summary: event.summary, body: event.body)
        // 上次进程留下的:收件的任务已经断了,往上交
        guard event.seq > startupBoundary else { return forward(source, emit: emit, past: address.taskID) }
        arrived(address.taskID)
        hand(source, emit: emit, to: address.taskID)
    }

    // MARK: - 插件的结果(ADR-0045)

    /// 只读发给本节点任务的;收件的任务断了、收场了、正在被停的,往上交
    func receiveOutcome(_ event: SubscriberEvent, emit: EmitHandle, node: String) {
        let fields = MainAgentPort.fields(event.body)
        guard let recipient = fields["to"], recipient != TaskEventType.mainKind, kind(of: recipient) == node else { return }
        if let number = event.subject { delegations.questions[recipient]?.remove(number) }
        let source = SourceEvent(id: "\(event.seq)", type: event.type, subject: event.subject, summary: event.summary,
                                 body: event.body)
        guard event.seq > startupBoundary, isOpen(recipient), !isStopping(recipient),
              let (title, text) = PluginOutcome.text(type: event.type, body: event.body) else {
            return forward(source, emit: emit, past: recipient)
        }
        let message = UserMessage(
            id: "\(Self.resultMessagePrefix)\(event.seq)",
            content: [.text(TextBlock(text: EventInputLabel.render(source: .plugin, title: title, body: text)))],
            source: .user)
        delegations.delivered[recipient, default: [:]][message.id] = (source, emit)
        if !push(message, to: recipient, emit: emit) { forward(source, emit: emit, past: recipient) }
    }

    /// 问出去的那件不会有回话了(没发出去,或结果记不下来):在等且没别的可等的叫起来
    func dropQuestion(_ number: String, of taskID: String) {
        delegations.questions[taskID]?.remove(number)
        guard suspended[taskID] != nil, outstanding(taskID) == 0 else { return }
        let text = EventInputLabel.render(source: .plugin, title: "动作 \(number) 的结果记不下来",
                                          body: "不确定做没做,也不会再有回话。接着做完手上的事")
        wake(taskID, [UserMessage(id: "\(Self.resultMessagePrefix)lost-\(number)",
                                  content: [.text(TextBlock(text: text))], source: .user)])
    }

    /// 插件的结果往上交:干活 Agent 节点发不了 `outcome.*`,由插件节点的名义补一条
    private func forwardOutcome(_ event: SourceEvent, emit: EmitHandle, past recipient: String) {
        guard case .object(var body) = event.body else { return }
        body["to"] = .string(openAncestor(of: recipient) ?? TaskEventType.mainKind)
        let copy = SourceEvent(id: "\(event.subject ?? "?"):forward:\(event.id)", type: event.type, subject: event.subject,
                               summary: event.summary, body: .object(body))
        let parent = emit.event
        let reissue = reissueOutcome
        Task { await reissue?(copy, parent) }
    }

    /// 交给收件的任务;它收场了、正在被停的不叫它,往上交
    private func hand(_ event: SourceEvent, emit: EmitHandle, to recipient: String) {
        guard isOpen(recipient), !isStopping(recipient) else { return forward(event, emit: emit, past: recipient) }
        guard !silenced(event, for: recipient) else { return }
        let message = resultMessage(event)
        delegations.delivered[recipient, default: [:]][message.id] = (event, emit)
        if !push(message, to: recipient, emit: emit) { forward(event, emit: emit, past: recipient) }
    }

    /// 和主 Agent 读结果同一个写法(标成资料、行首〔转义)
    private func resultMessage(_ event: SourceEvent) -> UserMessage {
        let taskID = event.subject ?? "?"
        let fields = MainAgentPort.fields(event.body)
        // 主 Agent 不读非用户停的那种;派活方要读:它还在等这一件
        let (title, text) = MainAgentPort.result(type: event.type, subject: taskID, summary: event.summary, fields)
            ?? ("任务 \(taskID) 已停止", "这件被停掉了,没有结果")
        return UserMessage(id: "\(Self.resultMessagePrefix)\(event.id)",
                           content: [.text(TextBlock(text: EventInputLabel.render(source: .task, title: title, body: text)))],
                           source: .user)
    }

    /// 收件的任务收场了:沿派活链往上再交一次(看板不认带 `forwarded` 的,不重复记账);整棵一起停掉的到此为止
    private func forward(_ event: SourceEvent, emit: EmitHandle, past recipient: String) {
        guard delegations.marks[recipient]?.cascadeStopped != true, case .object(var body) = event.body else { return }
        if event.type.hasPrefix("outcome.") { return forwardOutcome(event, emit: emit, past: recipient) }
        body["to"] = nil
        body["toKind"] = nil
        body["forwarded"] = .bool(true)
        let copy = SourceEvent(id: "\(event.subject ?? "?"):forward:\(event.id)", type: event.type, subject: event.subject,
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
        if delegations.chains[rootSeq] == Self.chainReminderCount { onLongChain?(Self.chainReminderCount, delegations.topmost(of: taskID)) }
        return delegations.marks[taskID]?.stoppedBeforeArrival
    }

    /// 整棵停到的下级早就做完了的,也记成停过:棵里别的任务(同级、隔代、派活方晚到的那句)再捎话叫不起来,
    /// 只有用户或主 Agent 能叫
    func haltIfFinished(_ taskID: String) {
        guard !isActive(taskID), var past = lastEnd(of: taskID) else { return }
        past.halt = .stopped
        ended[taskID] = past
    }

    /// 停一件连它派出的整棵一起停。handle:那条停止事件的句柄,卡上点的为 nil
    func stop(_ taskID: String, handle: EmitHandle?) {
        let below = descendants(of: taskID)
        let tree = below + [taskID]
        // 整棵里一件没结束的都没有:没有可停的,谁也不记停过(记了,以后接着做时它们叫不起来)
        let live = tree.contains(where: isUnsettled)
        // 在停下级之前记:停完下级它名下就没有没回来的了
        for id in tree where outstanding(id) > 0 { running[id]?.stoppedWhileWaiting = true }
        // 停之前数:它自己早结束了(或正在收尾、没赶上)的话,回给发停止的一方的是「下面停了几件」。
        // 只数真的停下的(在跑、排队、在等、派活没送到),早做完、只是有话在路上的不算
        let halting = below.filter { isActive($0) || delegations.unarrived.contains($0) }.count
        if let handle, halting > 0 { delegations.stoppedBelow[handle.event.seq] = halting }
        if live { below.forEach { stopOne($0, handle: nil, cascaded: true) } }
        stopOne(taskID, handle: handle, cascaded: false)
        // 只有在跑(收尾时可能没赶上)、在重开的还会回「没送到」;别的这条停止到此为止,记的件数不留
        if let handle, running[taskID] == nil, reviving[taskID] == nil { delegations.stoppedBelow[handle.event.seq] = nil }
        // 被停的这件自己早结束了、下面还有没结束的:它也记成停过,下级的话叫不起它
        if live { haltIfFinished(taskID) }
    }

    /// 本身在跑、排队、在等,或者有派活、捎话(谁发的都算)、结果还在路上
    private func isUnsettled(_ taskID: String) -> Bool {
        isActive(taskID) || delegations.unarrived.contains(taskID) || delegations.noticesInTransit[taskID, default: 0] > 0
            || delegations.peerNoticesInTransit[taskID, default: 0] > 0 || delegations.resultsInTransit[taskID, default: 0] > 0
    }

    /// 整棵下级(不含自己),最下面的在前。直接下级是池子自己记的并上看板认得的;记号成环走到转回来为止
    private func descendants(of taskID: String) -> [String] {
        var seen: Set<String> = [taskID]
        var found: [String] = []
        let recorded = recordedChildren()
        func visit(_ id: String) {
            for child in delegations.children[id, default: []] + recorded[id, default: []] where seen.insert(child).inserted {
                visit(child)
                found.append(child)
            }
        }
        visit(taskID)
        return found
    }
}
