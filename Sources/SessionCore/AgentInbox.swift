import Foundation

// 收件口:对应 DSH core/agent-loop/src/inbox.ts(inboxProjectionDefinition:94-129 与它用到的
// spliceQueue、foldInboxSplice:31-86,ReactLoopInbox:138-318)与 core/agent/src/types.ts 的收件口契约(InboxTarget:40、
// InboxState:43-46、agent/inbox/spliced:110-116)与实时通知(runtime-types.ts:376-402)。
// 名字沿用 Vela 的 AgentInbox(ADR-0033 5.5)。
// 收件口本身就是一个投影:状态是两格队列(next-turn / next-step)加两份名单(pending:读走了、
// 这一步还没开;interrupted:被打断的轮留下的)。四条规矩照 inbox.ts:222-244,详见 apply。
// 对外是命令外壳:每次改动都是往日志追加一条 agent/inbox/spliced 事件(经 session.append),
// 自己不另存状态;claimed / discarded / inserted 三个实时通知是 Agent 内的通知,不进日志,
// 发出顺序照 DSH:一条改动先逐条 discarded 后逐条 inserted(inbox.ts:478-484)。
// DSH 的 dispatch 是 agent 作用域的播报总线;这里收成三个可设置的闭包,由接线方给。

// MARK: - 投影状态

/// 收件口的两格队列(DSH InboxState / inboxProjectionSchema,inbox.ts:42-45)。线上键名
/// 与 DSH 相同(next-turn / next-step);它也是收件口投影的客户端视图(DSH InboxWireState,
/// types.ts:63-66——Swift 的 UserMessage 本身可无损转 JSON,不需要另立 JSON 安全形状)。
public struct InboxQueues: Sendable, Equatable, Codable {
    /// 等下一轮的提示。
    public var nextTurn: [UserMessage]
    /// 等下一步边界的输入。
    public var nextStep: [UserMessage]

    public init(nextTurn: [UserMessage] = [], nextStep: [UserMessage] = []) {
        self.nextTurn = nextTurn
        self.nextStep = nextStep
    }

    /// 线上键名与 DSH 逐字相同。
    private enum CodingKeys: String, CodingKey {
        case nextTurn = "next-turn"
        case nextStep = "next-step"
    }

    /// 按格取放。
    public subscript(target: InboxTarget) -> [UserMessage] {
        get { target == .nextTurn ? nextTurn : nextStep }
        set {
            if target == .nextTurn {
                nextTurn = newValue
            } else {
                nextStep = newValue
            }
        }
    }
}

/// DSH 的线上收件口值(types.ts:63-66)与这里的视图是同一个形状。
public typealias InboxWireState = InboxQueues

/// 为一个未开的步记下的两份批:当前读走的,与被打断的轮留下的
/// (DSH inboxClaimSchema,inbox.ts:57-61)。
public struct InboxClaimLists: Sendable, Equatable, Codable {
    /// 读走了、这一步还没开的批。
    public var pending: [UserMessage]
    /// 被打断的轮留下的批。
    public var interrupted: [UserMessage]

    public init(pending: [UserMessage] = [], interrupted: [UserMessage] = []) {
        self.pending = pending
        self.interrupted = interrupted
    }
}

/// 收件口投影的状态:两格队列加两份名单(DSH inboxStateSchema,inbox.ts:63-76)。
public struct InboxProjectionState: Sendable, Equatable, Codable {
    public var queues: InboxQueues
    public var claim: InboxClaimLists

    public init(queues: InboxQueues = InboxQueues(), claim: InboxClaimLists = InboxClaimLists()) {
        self.queues = queues
        self.claim = claim
    }
}

// MARK: - 投影定义

/// 对一份队列应用已归一化的 splice,并跨两格查消息身份;返回(移除的, 新队列)
/// (DSH spliceQueue,inbox.ts:84-97)。重复身份抛错。投影折叠与命令外壳共用同一份实现。
func spliceQueue(_ inbox: InboxQueues, _ splice: InboxSplice, removedCount: Int) throws -> (removed: [UserMessage], queues: InboxQueues) {
    var queue = inbox[splice.target]
    let removed = Array(queue[splice.start..<(splice.start + removedCount)])
    queue.replaceSubrange(splice.start..<(splice.start + removedCount), with: splice.inserted)
    var queues = inbox
    queues[splice.target] = queue
    var ids = Set<MessageId>()
    for message in queues.nextTurn + queues.nextStep {
        if !ids.insert(message.id).inserted {
            throw SessionError.invalidPayload("message \"\(message.id)\" is already pending")
        }
    }
    return (removed, queues)
}

/// 收件口投影定义:照 DSH core/agent-loop/src/inbox.ts:215-250 的 inboxProjectionDefinition。
/// key "inbox"、stateVersion 3,与 DSH 一致。
public struct InboxProjection: SessionProjectionDefinition {
    public static let key = "inbox"
    public static let stateVersion = 3

    public init() {}

    public static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> InboxProjectionState {
        InboxProjectionState()
    }

    /// 折算的四条规矩,逐条照 inbox.ts:222-244:
    /// - `agent/inbox/spliced`:先校验位置与条数,再改队列。只移除、没带 `outcome` 的是
    ///   「读走」,移除的进 pending;带 `outcome: canceled` 的是作废,把这些 id 从两份名单里
    ///   去掉(同一条又插回来的除外)。两格出现重复 id 抛错。
    /// - `step/start`:清空 pending(读走算结算了);pending 本来就空时原样返回传入的状态。
    /// - `turn/end`:清空 pending;原因是 interrupted 时把它转成 interrupted,否则也清空;
    ///   两份名单本来就空时原样返回。
    /// - `session/end-seed { inherited: true }`:两份名单都清(分叉继承父会话的队列,
    ///   不继承它没开步的读走);其余原样返回。
    /// 不关心的事件原样返回传入的状态——登记处用 == 判断,这是 DSH `Object.is` 同引用的对应物。
    public func apply(_ state: InboxProjectionState, event: SessionEvent) throws -> InboxProjectionState {
        switch event.data {
        case .agentInboxSpliced(let splice):
            return try foldSplice(state, splice, seq: event.seq.value)
        case .stepStart:
            if state.claim.pending.isEmpty { return state }
            var next = state
            next.claim.pending = []
            return next
        case .turnEnd(let data):
            if state.claim.pending.isEmpty && state.claim.interrupted.isEmpty { return state }
            var next = state
            next.claim.pending = []
            next.claim.interrupted = data.reason == .interrupted ? state.claim.pending : []
            return next
        case .sessionEndSeed(let data):
            guard data.inherited == true,
                  !(state.claim.pending.isEmpty && state.claim.interrupted.isEmpty) else { return state }
            var next = state
            next.claim = InboxClaimLists()
            return next
        default:
            // 其余会话事件不动收件口(inbox.ts:240-242)。
            return state
        }
    }

    /// 应用一条已持久化的 splice 并结算 claim(DSH foldInboxSplice,inbox.ts:148-162)。
    private func foldSplice(_ state: InboxProjectionState, _ splice: InboxSplice, seq: Int) throws -> InboxProjectionState {
        do {
            let removedCount = splice.removedCount ?? 0
            let length = state.queues[splice.target].count
            // Swift 的 Int 恒为整数且无 NaN,DSH 的 isSafeInteger/trunc 检查只剩非负与越界两条
            // (inbox.ts:108-110)。
            if splice.start < 0 || splice.start > length
                || removedCount < 0 || splice.start + removedCount > length {
                throw SessionError.invalidPayload("invalid inbox splice")
            }
            let (removed, queues) = try spliceQueue(state.queues, splice, removedCount: removedCount)
            var next = state
            next.queues = queues
            if removed.isEmpty { return next }
            if splice.outcome != .canceled {
                // 只移除、没带结局:读走,记一笔 claim(inbox.ts:153-155)。
                next.claim.pending += removed
                return next
            }
            // 作废:这些 id 从两份名单去掉;同一条又插回来的除外(inbox.ts:158-161)。
            var discarded = Set(removed.map(\.id))
            for message in splice.inserted {
                discarded.remove(message.id)
            }
            next.claim.pending = next.claim.pending.filter { !discarded.contains($0.id) }
            next.claim.interrupted = next.claim.interrupted.filter { !discarded.contains($0.id) }
            return next
        } catch {
            // 折叠期的坏 splice 都带会话序号上下文;DSH 把原错误挂在 cause 上
            // (inbox.ts:113-115),这里并进消息文本。
            throw SessionError.invalidPayload("invalid persisted inbox splice at session seq \(seq): \(error)")
        }
    }
}

extension InboxProjection: SessionProjectionWiring {
    /// 客户端视图就是两格队列;claim 名单不出主机(DSH wire.view,inbox.ts:245-248)。
    public typealias View = InboxQueues

    /// 队列对象按内容比较:claim-only 的变化(如 step/start 清 pending)不产生视图变更,
    /// 不发通知——DSH 靠视图复用引用达成,这里靠值相等。
    public func view(_ state: InboxProjectionState) -> InboxQueues {
        state.queues
    }

    // summary 用协议缺省 true。
}

// MARK: - 命令外壳

/// 收件口的实时通知(Agent 内的通知,不进日志;DSH 的 agent/inbox/{inserted,claimed,discarded},
/// runtime-types.ts:376-402)。DSH 的 dispatch 是 agent 作用域的播报总线,这里收成三个
/// 可设置的闭包,由接线方给;不设的省略。
public struct AgentInboxNotifications: Sendable {
    /// 一条消息进了活收件口。
    public var inserted: (@Sendable (UserMessage) -> Void)?
    /// 一条消息被读走、归入某个轮;第二个参数是认领它的轮号。
    public var claimed: (@Sendable (UserMessage, Int) -> Void)?
    /// 一条消息被作废。
    public var discarded: (@Sendable (UserMessage) -> Void)?

    public init(inserted: (@Sendable (UserMessage) -> Void)? = nil,
                claimed: (@Sendable (UserMessage, Int) -> Void)? = nil,
                discarded: (@Sendable (UserMessage) -> Void)? = nil) {
        self.inserted = inserted
        self.claimed = claimed
        self.discarded = discarded
    }
}

/// 驱动方持有的持久收件口命令外壳:照 DSH core/agent-loop/src/inbox.ts:307-487 的
/// ReactLoopInbox,实现 core/agent/src/types.ts 的 Inbox 契约。每次改动都是往日志追加一条
/// `agent/inbox/spliced` 事件(经 session.append),自己不另存状态;读状态一律走 readState
/// 闭包(接线方给它投影的当前状态)。mutate 对 start / deleteCount 的归一化照 DSH
/// (inbox.ts:458-467):负数 start 从队尾数、夹到 0,越界 start 夹到队尾,deleteCount 夹到
/// [0, 余下长度];Swift 的 Int 没有 NaN 与小数,DSH 的 trunc 两步不复存在。
public final class AgentInbox: Sendable {
    /// clear() 是否作废了最近一次 claim 读走的批(inbox.ts:309)。
    private let stateLock = NSLock()
    private nonisolated(unsafe) var claimDiscarded = false

    private let session: SessionLog
    /// 这个收件口记在哪一场会话里(换对话搬没读的输入时,图要跟着从这一场的目录搬到那一场)
    public var sessionID: SessionId { session.id }
    private let readState: @Sendable () throws -> InboxProjectionState
    private let notifications: AgentInboxNotifications

    /// - Parameters:
    ///   - session: 持久事件往这里追加。
    ///   - readState: 活收件口投影状态的读器(通常接登记处的收件口投影)。
    ///   - notifications: 实时的 inserted / claimed / discarded 通知;省略即不发。
    public init(session: SessionLog,
                readState: @escaping @Sendable () throws -> InboxProjectionState,
                notifications: AgentInboxNotifications = AgentInboxNotifications()) {
        self.session = session
        self.readState = readState
        self.notifications = notifications
    }

    /// 从登记处的收件口投影手柄接读状态的常用形状。
    public convenience init(session: SessionLog,
                            handle: SessionProjectionHandle<InboxProjection>,
                            notifications: AgentInboxNotifications = AgentInboxNotifications()) {
        self.init(session: session,
                  readState: { try handle.stateOf(session) },
                  notifications: notifications)
    }

    private enum ClaimSource {
        case pending
        case interrupted
    }

    // MARK: 读

    /// 等下一轮的提示(inbox.ts:318-320)。
    public var nextTurn: [UserMessage] {
        get throws { try readState().queues.nextTurn }
    }

    /// 等下一步边界的输入(inbox.ts:323-325)。
    public var nextStep: [UserMessage] {
        get throws { try readState().queues.nextStep }
    }

    /// 两格里是否还有活(inbox.ts:352-355)。
    public var hasPending: Bool {
        get throws {
            let queues = try readState().queues
            return !queues.nextTurn.isEmpty || !queues.nextStep.isEmpty
        }
    }

    // MARK: 命令

    /// 把为未开步读走的批放回 next-turn 队首——轮在 step/start 之前就结束的场合;
    /// clear() 作废过就不放。调它要在 turn/end 结算 claim 之前
    /// (inbox.ts:327-335)。
    public func returnClaims() throws {
        if !isClaimDiscarded() {
            try returnClaim(.pending)
        }
    }

    /// 把被打断的轮留下的批放回队首;正常结束的轮之后是无操作(inbox.ts:337-340)。
    public func restoreInterrupted() throws {
        try returnClaim(.interrupted)
    }

    /// 按顺序前插一份名单,已在队列里的跳过(inbox.ts:343-349);已经入过账的也跳过。
    /// 后一条是 Vela 多出来的对账:DSH 在 step/start 之前读走,由 step/start 结算,读走到结算之间不入账;
    /// 这里步开了才读插队格(步边界先问挂钩,收了口就不读),读走的批在步里入账——入账之后进程退出,
    /// 补收尾把这批记成被打断的轮留下的,不核对就放回去,同一句会再入账一次
    private func returnClaim(_ source: ClaimSource) throws {
        // 读名单、对账、落事件在日志的锁内一次做完(与 claim、clear 同一个写法):中间插进一次入账,
        // 对账就对着旧的账面做,已入账的那句会被放回去
        try session.withExclusiveAccess {
            let state = try readState()
            let claims = source == .pending ? state.claim.pending : state.claim.interrupted
            if claims.isEmpty { return }
            let queued = Set((state.queues.nextTurn + state.queues.nextStep).map(\.id))
            var recorded = Set<MessageId>()
            for event in session.snapshotEvents() {
                if case .userMessage(let message) = event.data { recorded.insert(message.id) }
            }
            try splice(.nextTurn, 0, 0, claims.filter { !queued.contains($0.id) && !recorded.contains($0.id) })
        }
    }

    /// 作废全部待处理输入,先清 next-step 再清 next-turn;作废过的批不再被 returnClaims
    /// 放回(inbox.ts:358-362)。
    public func clear() throws {
        try session.withExclusiveAccess {
            setClaimDiscarded(true)
            try splice(.nextStep, 0, try nextStep.count, [])
            try splice(.nextTurn, 0, try nextTurn.count, [])
        }
    }

    /// 读走为一步提议的完整批:全部 next-step,加上 target 为 next-turn 时的 next-turn 队首
    /// 一条;逐条发 claimed(inbox.ts:370-376)。读队列与两次读走在同一把日志锁内,中间插不进别的改动。
    @discardableResult
    public func claim(_ target: InboxTarget, turn: Int) throws -> [UserMessage] {
        try session.withExclusiveAccess {
            setClaimDiscarded(false)
            var claimed = try mutate(.nextStep, 0, try nextStep.count, [], discardRemoved: false)
            if target == .nextTurn {
                claimed += try mutate(.nextTurn, 0, 1, [], discardRemoved: false)
            }
            for message in claimed {
                notifications.claimed?(message, turn)
            }
            return claimed
        }
    }

    /// 往一份待处理名单追加一条(inbox.ts:383-385)。
    public func append(_ target: InboxTarget, _ message: UserMessage) throws {
        try splice(target, try readState().queues[target].count, 0, [message])
    }

    /// 往一份待处理名单前插一条(inbox.ts:392-394)。
    public func prepend(_ target: InboxTarget, _ message: UserMessage) throws {
        try splice(target, 0, 0, [message])
    }

    /// 原位替换一条待处理消息;不在队列里返回 false(inbox.ts:402-407)。
    @discardableResult
    public func replace(messageId: MessageId, newMessage: UserMessage) throws -> Bool {
        guard let location = try locate(messageId) else { return false }
        try splice(location.target, location.index, 1, [newMessage])
        return true
    }

    /// 移除一条待处理消息;不在队列里返回 false(inbox.ts:414-419)。
    @discardableResult
    public func remove(messageId: MessageId) throws -> Bool {
        guard let location = try locate(messageId) else { return false }
        try splice(location.target, location.index, 1, [])
        return true
    }

    /// 标准 splice 语义,归一化结果记进日志;带移除时记作废并逐条发 discarded,插入逐条发
    /// inserted;返回被移除的消息(inbox.ts:429-436)。
    @discardableResult
    public func splice(_ target: InboxTarget, _ start: Int, _ deleteCount: Int, _ inserted: [UserMessage]) throws -> [UserMessage] {
        try mutate(target, start, deleteCount, inserted, discardRemoved: true)
    }

    // MARK: 内部

    /// 跨两份名单定位一个身份,next-turn 先、next-step 后(inbox.ts:439-446)。
    private func locate(_ messageId: MessageId) throws -> (target: InboxTarget, index: Int)? {
        let queues = try readState().queues
        for target in [InboxTarget.nextTurn, .nextStep] {
            if let index = queues[target].firstIndex(where: { $0.id == messageId }) {
                return (target, index)
            }
        }
        return nil
    }

    /// 提交一条归一化改动并发布实时通知(inbox.ts:449-486):先在本地位上算 removed 并查
    /// 重复身份(坏改动在落日志之前就拒),再经 session.append 落一条事件,然后按 DSH 的
    /// 顺序发通知——先逐条 discarded,后逐条 inserted。
    /// 整段在日志的锁内跑:读状态、查、追加要一气呵成(DSH 靠 JS 单线程保证)。不这样的后果不只是
    /// 乱序——两条线程并发改动时,后落日志的那条改动可能已经折不回去,而事件一旦入日志就抹不掉,
    /// 那场会话从此每次折叠都抛错、读不回来。
    private func mutate(_ target: InboxTarget,
                        _ start: Int,
                        _ deleteCount: Int,
                        _ inserted: [UserMessage],
                        discardRemoved: Bool) throws -> [UserMessage] {
        try session.withExclusiveAccess {
            let queues = try readState().queues
            let inbox = queues[target]
            // 归一化照 DSH(inbox.ts:458-467);Swift Int 无 NaN,trunc 两步并入取值。
            let actualStart = start < 0 ? max(inbox.count + start, 0) : min(start, inbox.count)
            let actualDeleteCount = min(max(deleteCount, 0), inbox.count - actualStart)
            if actualDeleteCount == 0 && inserted.isEmpty { return [] }
            let outcome: InboxSpliceOutcome? = discardRemoved && actualDeleteCount > 0 ? .canceled : nil
            let splice = InboxSplice(
                target: target,
                start: actualStart,
                removedCount: actualDeleteCount == 0 ? nil : actualDeleteCount,
                inserted: inserted,
                outcome: outcome,
            )
            let (removed, _) = try spliceQueue(queues, splice, removedCount: actualDeleteCount)
            let event = try session.append(.agentInboxSpliced(splice))
            if discardRemoved {
                for message in removed {
                    notifications.discarded?(message)
                }
            }
            guard case .agentInboxSpliced(let data) = event.data else {
                fatalError("session append returned a different payload than the one appended")
            }
            for message in data.inserted {
                notifications.inserted?(message)
            }
            return removed
        }
    }

    private func isClaimDiscarded() -> Bool {
        stateLock.withLock { claimDiscarded }
    }

    private func setClaimDiscarded(_ value: Bool) {
        stateLock.withLock { claimDiscarded = value }
    }
}
