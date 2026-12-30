import Foundation

/// 一条事件套不上看板(读不出、没有对应的卡、走列不合规矩):带序号报出,看板跳过这一条(ADR-0024 4.6 第 9 条)
public struct TaskBoardRejection: Error, Sendable, Equatable, CustomStringConvertible {
    public let seq: Int
    public let reason: String

    public var description: String { "第 \(seq) 条:\(reason)" }
}

/// 任务看板(ADR-0024 4.6):每件任务一张卡,卡在几列之间往前走,谁推的、什么时候推的都记在卡上。
/// 状态全由事件算出:平时来事件与启动时重放走的是同一个 apply,处理时不看时钟、不取随机数,
/// 卡上的时刻一律取事件上 hub 盖的收到时刻;不另存第二份状态。
/// 对外两个口:订阅状态变化(cardChanges)、按任务号查(card(taskID:))。
/// 读(查卡、订阅)可以在任意线程并发;写(apply、replay)只能串行调用——事件的先后就是卡的走法,
/// 并发喂进来先后不定,结果也就不定。节点适配器的取件循环天然串行。
public final class TaskLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var cardsByID: [String: TaskCard] = [:]
    /// 建卡先后(按任务号),allCards 按它排
    private var order: [String] = []
    private var rejected: [TaskBoardRejection] = []
    private var subscribers: [Int: AsyncStream<TaskCard>.Continuation] = [:]
    private var nextSubscriberID = 0
    private var observers: [Int: @Sendable (TaskCard) -> Void] = [:]
    /// 组装根作为事件来源时的 id:只有它交来的「进程重启」失败按补发处理(不改「谁在做」)
    private let appSource: String

    /// appSource:组装根在路由表里的来源 id(补发「进程重启」失败的那一方,ADR-0024 4.6 第 6 条)
    public init(appSource: String = "app") {
        self.appSource = appSource
    }

    // MARK: - 对外两个口

    /// 按任务号查
    public func card(taskID: String) -> TaskCard? {
        lock.withLock { cardsByID[taskID] }
    }

    /// 全部卡,按建卡先后
    public var allCards: [TaskCard] {
        lock.withLock { order.compactMap { cardsByID[$0] } }
    }

    /// 谁派出了哪几件(派活事件里的 `by`):上级 → 直接下级,按建卡先后;整份看板只扫一遍
    public func spawnedByParent() -> [String: [String]] {
        lock.withLock {
            order.reduce(into: [:]) { children, taskID in
                if let parent = cardsByID[taskID]?.dispatchedBy { children[parent, default: []].append(taskID) }
            }
        }
    }

    /// 套不上而被跳过的事件(按处理先后)
    public var rejections: [TaskBoardRejection] {
        lock.withLock { rejected }
    }

    /// 订阅状态变化:每次某张卡变了,推一份它的新状态(重放时同样会推)。不缓冲上限,订阅方慢也不丢。
    /// 要「现状 + 之后的变化」:先订阅、再读 allCards——两步之间的变化会在流里再推一遍,不会漏(重复推的以新为准)。
    public func cardChanges() -> AsyncStream<TaskCard> {
        let (stream, continuation) = AsyncStream<TaskCard>.makeStream(bufferingPolicy: .unbounded)
        let id = lock.withLock { () -> Int in
            defer { nextSubscriberID += 1 }
            subscribers[nextSubscriberID] = continuation
            return nextSubscriberID
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.lock.withLock { self.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// 同步观察状态变化:每次某张卡变了,在 apply 的调用方线程上、apply 返回之前调一次(重放时同样会调)。
    /// 只读通知,不改处理:给要「apply 返回时已经排上」的一方用(如记忆跟着看板写档案,退出前等写完才盖得住刚结束的卡)。
    /// 回调要快、不能再调 apply。返回的观察 `cancel()` 即注销;多个观察方各自独立。
    /// `cancel()` 与正在进行的 apply 并发时,这次 apply 可能还会再调一次(apply 先取好观察方名单再逐个调)
    public func observeCards(_ handler: @escaping @Sendable (TaskCard) -> Void) -> CardObservation {
        let id = lock.withLock { () -> Int in
            defer { nextSubscriberID += 1 }
            observers[nextSubscriberID] = handler
            return nextSubscriberID
        }
        return CardObservation { [weak self] in
            guard let self else { return }
            _ = self.lock.withLock { self.observers.removeValue(forKey: id) }
        }
    }

    // MARK: - 处理事件

    /// 处理一条事件,返回它推动后的那张卡;套不上抛 TaskBoardRejection(同时记进 rejections),看板不变。
    /// 只能串行调用(见类型说明)。
    @discardableResult
    public func apply(_ event: TaskBoardEvent) throws -> TaskCard {
        let outcome: Result<TaskCard, TaskBoardRejection> = lock.withLock {
            let existing = event.subject.flatMap { cardsByID[$0] }
            let result = Result { try TaskCardTransition.next(existing, for: event, appSource: appSource).stamped(event.seq) }
                .mapError { TaskBoardRejection(seq: event.seq, reason: "\($0)") }
            switch result {
            case .success(let card):
                if cardsByID[card.taskID] == nil { order.append(card.taskID) }
                cardsByID[card.taskID] = card
            case .failure(let rejection):
                rejected.append(rejection)
            }
            return result
        }
        let card = try outcome.get()
        let (handlers, listeners) = lock.withLock { (Array(observers.values), Array(subscribers.values)) }
        handlers.forEach { $0(card) }
        listeners.forEach { $0.yield(card) }
        return card
    }

    /// 按序喂一段事件(重放、测试复现用);套不上的跳过,照常处理其余的。返回这一段里被跳过的。
    /// 与 apply 同样只能串行调用。
    @discardableResult
    public func replay(_ events: [TaskBoardEvent]) -> [TaskBoardRejection] {
        events.compactMap { event in
            do {
                try apply(event)
                return nil
            } catch let rejection as TaskBoardRejection {
                return rejection
            } catch {
                return TaskBoardRejection(seq: event.seq, reason: "\(error)")
            }
        }
    }
}

/// 一个同步观察(`TaskLedger.observeCards`):`cancel()` 注销,重复调无害
public final class CardObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (@Sendable () -> Void)?

    init(onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    public func cancel() {
        let pending = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { onCancel = nil }
            return onCancel
        }
        pending?()
    }
}

/// 套不上的原因(转成 TaskBoardRejection 前的内部错误)
struct TaskCardMismatch: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// 一条事件把一张卡推成什么样(纯函数:同样的卡 + 同样的事件,结果永远相同)
enum TaskCardTransition {
    private struct Forwarded: Decodable {
        let forwarded: Bool?
    }

    static func next(_ card: TaskCard?, for event: TaskBoardEvent, appSource: String) throws -> TaskCard {
        guard let type = TaskEventType(event.type) else {
            throw TaskCardMismatch("「\(event.type)」不是看板认得的任务事件")
        }
        guard let taskID = event.subject, !taskID.isEmpty else {
            throw TaskCardMismatch("「\(event.type)」没有任务号(subject)")
        }
        // 往上转交的那份副本(ADR-0044):原件已经记过账
        if let card, (try? TaskEventBody.decode(Forwarded.self, from: event.body))?.forwarded == true { return card }
        switch type {
        case .dispatch(let kind):
            guard card == nil else { throw TaskCardMismatch("任务号 \(taskID) 已经有卡,重复的派活") }
            let body = try decode(TaskEventBody.Dispatch.self, event)
            var created = TaskCard(taskID: taskID, kind: kind, instruction: body.instruction,
                                   column: .dispatched, dispatchedAt: event.recordedAt)
            created.dispatchedBy = body.by
            created.todoNumber = Self.todoNumber(from: body.todo)
            created.handlings.append(handling(event, .moved(to: .dispatched)))
            return created
        case .notice(TaskEventType.mainKind):
            // 给主 Agent 的捎话不是一件任务的事:不建卡、不添经手(subject 是发它的任务号)
            return try existing(card, taskID, event)
        case .notice(let kind), .stop(let kind):
            var current = try existing(card, taskID, event)
            if let cardKind = current.kind, cardKind != kind {
                throw TaskCardMismatch("任务 \(taskID) 是 \(cardKind) 类型,对不上「\(event.type)」")
            }
            if case .notice = type { _ = try decode(TaskEventBody.Notice.self, event) }
            current.handlings.append(handling(event, type == .stop(kind: kind) ? .stop : .notice))
            return current
        case .undelivered:
            // 没送到 = 捎话或停止到的时候任务已经结束(4.6 第 3 条):卡必须已在完成、失败、已停止三列之一
            var current = try existing(card, taskID, event)
            guard current.column.isFinished else {
                throw TaskCardMismatch("任务 \(taskID) 还没结束(\(current.column.rawValue)),「没送到」套不上")
            }
            var handled = handling(event, .undelivered)
            handled.stoppedBelow = (try? TaskEventBody.decode(TaskEventBody.Undelivered.self, from: event.body))?.stoppedBelow ?? 0
            current.handlings.append(handled)
            return current
        case .progress:
            let body = try decode(TaskEventBody.Progress.self, event)
            if body.phase == .restart { return try restarted(try existing(card, taskID, event), body, event) }
            return try progress(try unfinished(card, taskID, event), body, event)
        case .completed:
            let body = try decode(TaskEventBody.Completed.self, event)
            var current = try card.map { try unfinished($0, taskID, event) } ?? orphan(taskID)
            current.conclusion = body.conclusion
            current.journalID = body.journalID ?? current.journalID
            current.noticesRead = body.noticesRead
            current.noticesUnread = body.noticesUnread
            current.usage = body.usage ?? current.usage // 排队中就停掉的轮没有用量,原来的留着
            return finish(current, .completed, event, worker: event.source)
        case .failed:
            let body = try decode(TaskEventBody.Failed.self, event)
            var current = try card.map { try unfinished($0, taskID, event) } ?? orphan(taskID)
            let reason = TaskFailureReason(rawValue: body.reason)
            current.failureReason = reason
            current.failureDetail = body.detail
            current.journalID = body.journalID ?? current.journalID
            current.noticesRead = body.noticesRead
            current.noticesUnread = body.noticesUnread
            current.usage = body.usage ?? current.usage // 排队中就停掉的轮没有用量,原来的留着
            // 组装根补发的失败(进程重启、派活没到干活 Agent)不是干活 Agent 推的,不改「谁在做」
            let worker = event.source == appSource ? current.worker : event.source
            return finish(current, reason == .stopped ? .stopped : .failed, event, worker: worker)
        }
    }

    /// 结束的卡接着做:回到「已派」,上一轮的结局清掉;步骤、经手记录、会话记录 id、用量接着用
    private static func restarted(_ card: TaskCard, _ body: TaskEventBody.Progress, _ event: TaskBoardEvent) throws -> TaskCard {
        guard card.column.isFinished else {
            throw TaskCardMismatch("任务 \(card.taskID) 还没结束(\(card.column.rawValue)),不能重新开始")
        }
        var current = card
        current.round = max(body.round ?? 0, card.round + 1)
        current.roundStepStart = card.steps.count
        current.worker = nil
        current.startedAt = nil
        current.endedAt = nil
        current.conclusion = nil
        current.failureReason = nil
        current.failureDetail = nil
        current.noticesRead = nil
        current.noticesUnread = nil
        return moved(current, .dispatched, event)
    }

    private static func progress(_ card: TaskCard, _ body: TaskEventBody.Progress, _ event: TaskBoardEvent) throws -> TaskCard {
        var current = card
        current.worker = event.source
        switch body.phase {
        case .start:
            try require(current, in: .dispatched, event)
            current.startedAt = event.recordedAt
            current.journalID = body.journalID ?? current.journalID
            return moved(current, .running, event)
        case .approvalPending:
            try require(current, in: .running, event)
            return moved(current, .awaitingApproval, event)
        case .approvalSettled:
            try require(current, in: .awaitingApproval, event)
            return moved(current, .running, event)
        case .stepStart:
            current.steps.append(TaskStep(seq: event.seq, tool: try steppingTool(card, body), note: "", at: event.recordedAt,
                                          callID: body.callID, detail: body.detail, state: .running))
            return current
        case .step:
            let tool = try steppingTool(card, body)
            let note = body.note ?? ""
            // 开始那一行按调用 id 找,只找还在跑的;特别长的 id 入库时会被抹成同一个占位符,撞上了再看说明对不对得上
            // 只在本轮里找:接着做的轮,调用 id 可能又从头编
            let waiting = card.steps.indices.dropFirst(card.roundStepStart).filter {
                card.steps[$0].state == .running && card.steps[$0].callID != nil && card.steps[$0].callID == body.callID
            }
            // 只有报了成没成的(新写法)才找:早先的事件各占一行,照旧
            if let ok = body.ok, let begun = waiting.last(where: { card.steps[$0].detail == body.detail }) ?? waiting.last {
                current.steps[begun].state = ok ? .ok : .failed
                current.steps[begun].note = note
                current.steps[begun].detail = body.detail ?? card.steps[begun].detail
            } else {
                let state = body.ok.map { $0 ? TaskStepState.ok : .failed } ?? TaskStepState(legacyNote: note)
                current.steps.append(TaskStep(seq: event.seq, tool: tool, note: note, at: event.recordedAt,
                                              callID: body.callID, detail: body.detail, state: state))
            }
            current.handlings.append(handling(event, .stepped))
            return current
        case .restart:
            return current // 在 `next` 里走另一支
        }
    }

    /// 走一步的工具名;不在进行中或等放行、没有工具名的套不上
    private static func steppingTool(_ card: TaskCard, _ body: TaskEventBody.Progress) throws -> String {
        guard card.column == .running || card.column == .awaitingApproval else {
            throw TaskCardMismatch("任务 \(card.taskID) 在 \(card.column.rawValue),步骤要在进行中或等放行时才走")
        }
        guard let tool = body.tool, !tool.isEmpty else {
            throw TaskCardMismatch("任务 \(card.taskID) 的步骤没有工具名")
        }
        return tool
    }

    /// 任务收尾时还在跑的一步:再没有谁来报它的结果,改成没成并写明为什么,不留一行永远在转
    private static func settled(_ steps: [TaskStep], reason: TaskFailureReason?) -> [TaskStep] {
        let why = switch reason {
        case .approvalDenied: "放行被拒"
        case .stopped: "已停止"
        case .processRestart: "进程重启,没做完"
        default: "没做完"
        }
        return steps.map { step in
            guard step.state == .running else { return step }
            var ended = step
            ended.state = .failed
            ended.note = why
            return ended
        }
    }

    /// 派活事件体的 `todo` 短号 → 待办编号:「t5」→ 5,裸数字也认;认不出为 nil(读不出当没有,不为它丢卡)
    private static func todoNumber(from written: String?) -> Int? {
        guard let written else { return nil }
        return Int(written.hasPrefix("t") ? written.dropFirst() : written[...])
    }

    /// 结果事件来了却没有卡:照样建一张,任务说明写「读不出」(4.6 第 9 条)
    private static func orphan(_ taskID: String) -> TaskCard {
        TaskCard(taskID: taskID, kind: nil, instruction: TaskCard.unreadableInstruction,
                 column: .dispatched, dispatchedAt: nil)
    }

    private static func finish(_ card: TaskCard, _ column: TaskColumn, _ event: TaskBoardEvent, worker: String?) -> TaskCard {
        var current = card
        current.endedAt = event.recordedAt
        current.worker = worker
        current.steps = settled(card.steps, reason: card.failureReason)
        return moved(current, column, event)
    }

    private static func moved(_ card: TaskCard, _ column: TaskColumn, _ event: TaskBoardEvent) -> TaskCard {
        var current = card
        current.column = column
        current.handlings.append(handling(event, .moved(to: column)))
        return current
    }

    private static func handling(_ event: TaskBoardEvent, _ action: TaskHandlingAction) -> TaskHandling {
        TaskHandling(seq: event.seq, actor: event.source, at: event.recordedAt, action: action)
    }

    private static func existing(_ card: TaskCard?, _ taskID: String, _ event: TaskBoardEvent) throws -> TaskCard {
        guard let card else { throw TaskCardMismatch("任务 \(taskID) 没有卡,「\(event.type)」套不上") }
        return card
    }

    private static func unfinished(_ card: TaskCard?, _ taskID: String, _ event: TaskBoardEvent) throws -> TaskCard {
        let current = try existing(card, taskID, event)
        guard !current.column.isFinished else {
            throw TaskCardMismatch("任务 \(taskID) 已经结束(\(current.column.rawValue)),「\(event.type)」套不上")
        }
        return current
    }

    private static func require(_ card: TaskCard, in column: TaskColumn, _ event: TaskBoardEvent) throws {
        guard card.column == column else {
            throw TaskCardMismatch("任务 \(card.taskID) 在 \(card.column.rawValue),「\(event.type)」要求它在 \(column.rawValue)")
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ event: TaskBoardEvent) throws -> T {
        do {
            return try TaskEventBody.decode(type, from: event.body)
        } catch {
            throw TaskCardMismatch("「\(event.type)」的正文读不出")
        }
    }
}
