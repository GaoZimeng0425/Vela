import Foundation

// surface 层:对应 DSH core/session/src/surface.ts。
// 追加日志仍是唯一事实;surface 是「产消息的五种事件」的有序节点视图,派生历史从它折出。
// 与 DSH 的差别:SurfaceManager 在 DSH 里靠共享日志数组引用与 pendingPlan 做「先校验、
// 入日志后再折」的交叉;Swift 里追加全程持锁,校验与接纳在同一个临界区里先后发生,
// 校验不改状态、接纳只执行已验证的变换,原子性等价,pendingPlan 机制不需要。

// MARK: - 消息投影

/// 一条消息投影事件之前的只读历史(surface.ts:23-32)。
public struct SessionMessageProjectionContext: Sendable {
    /// 当前产消息事件在模型可见顺序里的序列号。
    public let nodes: [SessionSeq]
    /// 连续事件窗口;含候选(候选还没有提交)。
    public let events: [SessionEvent]
    /// 窗口第一条事件的绝对序号。
    public let baseSeq: SessionLogOffset
    /// 之前投影出的消息,按原始事件序号。
    public let messages: [SessionSeq: SessionMessage]
}

/// 插件自有事件对已有消息内容的纯改写(surface.ts:35-47)。校验完整的持久决定后才返回更新;
/// 保持消息身份,不改输入。定义要求是类实例,便于用身份跟踪「哪些定义被用到」。
public protocol SessionMessageProjection: AnyObject, Sendable {
    /// 本定义解释的事件类型;一种类型只有一个定义。
    var type: String { get }
    /// 校验并把这条事件折进给定的历史,返回按原始事件序号改动的消息。
    func project(_ event: SessionEvent, context: SessionMessageProjectionContext) throws -> [SessionSeq: SessionMessage]
}

// MARK: - 单事件的派生

/// 一条事件折成它派生的消息;不产消息的事件(boundary、attempt、只进日志的记录)返回 nil。
/// 空内容的 system/developer/assistant 不产消息但仍占 surface 位置;空内容的 user 消息照产
/// (DSH 只对前三种判空)。
/// // DSH core/session/src/surface.ts:109-152
public func deriveEventMessage(_ event: SessionEvent,
                               projectedMessages: [SessionSeq: SessionMessage] = [:]) -> SessionMessage? {
    if let projected = projectedMessages[event.seq] { return projected }
    switch event.data {
    case .userMessage(let message):
        return .user(message)
    case .systemMessage(let data):
        return data.message.content.isEmpty ? nil : .system(data.message)
    case .developerMessage(let data):
        return data.message.content.isEmpty ? nil : .developer(data.message)
    case .assistantMessage(let data):
        return data.message.content.isEmpty ? nil : .assistant(data.message)
    case .toolResult(let data):
        return .tool(data.message)
    default:
        return nil
    }
}

/// 事件是否带 surface 标记(类型合格 + 标记在场)。surface 故意遮住被替换的区间,所以它不是
/// 人类对话记录的正确来源;append 出身的事件才是,替换的副本只给模型。
/// // DSH core/session/src/surface.ts:67-93
public func isSurfaceEvent(_ event: SessionEvent) -> Bool {
    SessionEventData.isSurfaceEligibleType(event.type) && event.surfaceOp != nil
}

/// append 出身的 surface 事件:在自己的日志位置进 surface、从未是替换副本。
public func isAppendSurfaceEvent(_ event: SessionEvent) -> Bool {
    event.surfaceOp == .append && SessionEventData.isSurfaceEligibleType(event.type)
}

/// 替换出身的 surface 事件:遮蔽了一个已有 surface 区间而不是追加进尾。
public func isReplacementSurfaceEvent(_ event: SessionEvent) -> Bool {
    if case .replace = event.surfaceOp { return SessionEventData.isSurfaceEligibleType(event.type) }
    return false
}

// MARK: - 折叠结果

/// 折叠时观察到的一次替换(surface.ts:222-232)。
public struct SurfaceFoldReplacement: Sendable, Equatable {
    /// 执行替换的事件序号。
    public let seq: SessionSeq
    /// 声明的被替换区间起点(含)。
    public let start: SessionSeq
    /// 声明的被替换区间终点(含)。
    public let end: SessionSeq
    /// 实际被遮蔽的 surface 节点,按 surface 顺序。
    public let shadowedSeqs: [SessionSeq]
}

/// 完整回放一段日志的 surface 的结果(surface.ts:234-242)。
public struct SurfaceFoldResult: Sendable, Equatable {
    /// 当前 surface 事件序列号,按模型可见顺序。
    public let nodes: [SessionSeq]
    /// 替换操作,按事件顺序。
    public let replacements: [SurfaceFoldReplacement]
    /// 投影出的消息,按原始事件序号。
    public let projectedMessages: [SessionSeq: SessionMessage]
}

/// 当前 surface 上的一个 system 节点,含空的头节点(surface.ts:244-249)。
public struct SystemSurfaceNode: Sendable, Equatable {
    public let seq: SessionSeq
    /// 日志里这条消息的 content 数组是否没有块;内容是空文本块的节点不算空。
    public let isEmpty: Bool
}

/// 活 surface 的一次只读快照(DSH 的 `SessionSurface` 接口收成值快照;增量读取由
/// `SessionLog` 在锁内完成)。
public struct SessionSurfaceSnapshot: Sendable, Equatable {
    /// 当前 surface 事件序列号,按模型可见顺序。
    public let nodes: [SessionSeq]
    /// 当前 system 节点,按 surface 顺序;每次读取时从 surface 扫出。
    public let systemNodes: [SystemSurfaceNode]
    /// 已提交的位置替换的单调计数(DSH `replaceGeneration`)。
    public let replaceGeneration: Int
    /// 已提交的替换与插件消息改动的单调计数(DSH `contentGeneration`)。
    public let contentGeneration: Int
}

// MARK: - 折叠状态与计划

/// 完整折叠与增量折叠共享的可变状态(session-store/surface.ts:35-42)。
struct SurfaceFoldState {
    var nodes: [SessionSeq] = []
    var replaceGeneration = 0
    var contentGeneration = 0
    var projectedMessages: [SessionSeq: SessionMessage] = [:]
    /// 用到的消息投影定义,按身份;定义被移除后缓存不可再读。
    var usedProjections: [ObjectIdentifier: SessionMessageProjection] = [:]
}

/// 一个已校验、还没落进折叠状态的变换(session-store/surface.ts:44-55)。
enum SurfacePlan {
    case append(seq: SessionSeq)
    case replace(seq: SessionSeq,
                 start: SessionSeq,
                 end: SessionSeq,
                 startIdx: Int,
                 endIdx: Int,
                 shadowedSeqs: [SessionSeq])
    case project(projection: SessionMessageProjection, messages: [SessionSeq: SessionMessage])
}

/// 事件本地的 surface 资格与标记校验,返回操作;未知但可忽略的记录保留不透明元数据、
/// 不影响历史(surface.ts:283-309)。
func surfaceOpOf(_ event: SessionEvent) throws -> SurfaceOp? {
    if !SessionEventData.isSurfaceEligibleType(event.type) {
        if !SessionEventData.knownEventTypes.contains(event.type) && event.ignorable == true { return nil }
        if event.surfaceOp != nil {
            throw SessionError.surfaceContract("session event \"\(event.type)\" is not surface-eligible and cannot carry surfaceOp")
        }
        if event.sourceEventSeqs != nil {
            throw SessionError.surfaceContract("session event \"\(event.type)\" is not surface-eligible and cannot carry sourceEventSeqs")
        }
        return nil
    }
    guard let op = event.surfaceOp else {
        throw SessionError.surfaceContract("session event \"\(event.type)\" is surface-eligible and requires a surfaceOp marker")
    }
    return op
}

/// 引用的 sourceEventSeqs 对照更早的日志条目与替换区间(surface.ts:316-352)。
/// assistant/message 嵌入自己的流,禁带引用;引用必须非空、唯一、都早于本事件;
/// 替换时必须覆盖全部被遮蔽节点。
func assertSourceEventReferences(_ event: SessionEvent, shadowedSeqs: [SessionSeq]) throws {
    let raw = event.sourceEventSeqs
    if event.type == "assistant/message" && raw != nil {
        throw SessionError.surfaceContract("assistant/message embeds its source stream and cannot carry sourceEventSeqs")
    }
    var sources = Set<SessionSeq>()
    if let raw {
        if raw.isEmpty {
            throw SessionError.surfaceContract("sourceEventSeqs must not be empty")
        }
        var nonEarlierSource: SessionSeq?
        for source in raw {
            sources.insert(source)
            if nonEarlierSource == nil && source >= event.seq { nonEarlierSource = source }
        }
        if sources.count != raw.count {
            throw SessionError.surfaceContract("sourceEventSeqs must not contain duplicates")
        }
        if let nonEarlierSource {
            throw SessionError.surfaceContract("sourceEventSeqs must reference earlier events: \(nonEarlierSource) >= current seq \(event.seq)")
        }
    }
    let missing = shadowedSeqs.filter { !sources.contains($0) }
    if !missing.isEmpty {
        let joined = missing.map(\.description).joined(separator: ", ")
        throw SessionError.surfaceContract("surface replace: sourceEventSeqs must include every shadowed surface node; missing \(joined)")
    }
}

/// 工具新增对着它引用的不可变历史请求头解析(session-store/surface.ts:62-89)。
func assertDeveloperHeader(_ event: SessionEvent, read: (Int) -> SessionEvent?) throws {
    guard case .developerMessage(let data) = event.data else { return }
    guard let headerSeq = data.headerSeq else { return }
    guard headerSeq < event.seq, let headerEvent = read(headerSeq.value),
          case .requestHeader(let headerData) = headerEvent.data else {
        throw SessionError.surfaceContract("developer/message headerSeq must reference an earlier request/header")
    }
    for block in data.message.content {
        guard case .toolAddition(let addition) = block else { continue }
        let definitions = (headerData.header.tools ?? []).filter { $0.name == addition.toolName }
        if definitions.count != 1 {
            throw SessionError.surfaceContract("developer/message tool-addition \"\(addition.toolName)\" must name exactly one tool in headerSeq \(headerSeq)")
        }
        let definition = definitions[0]
        // description 必须是字符串、parameters 必须是对象,缺一不可。
        if case .object = definition.parameters {} else {
            throw SessionError.surfaceContract("developer/message tool-addition \"\(addition.toolName)\" requires a complete tool definition in headerSeq \(headerSeq)")
        }
        if let deferLoading = definition.deferLoading, deferLoading != true {
            throw SessionError.surfaceContract("developer/message referenced tool deferLoading must be true when present")
        }
    }
}

/// tool/result 的替换只许改内容:single 节点、目标是当前 tool/result,且除 message.content
/// 外逐字段相等(session-store/surface.ts:132-161)。两边的消息把 content 换成同一哨兵后比较,等价于
/// DSH 把 content 置 null 再做深层 JSON 相等。
func assertToolResultRewrite(_ event: SessionEvent, shadowedSeqs: [SessionSeq], read: (Int) -> SessionEvent?) throws {
    guard case .toolResult = event.data else { return }
    if shadowedSeqs.count != 1 {
        throw SessionError.surfaceContract("tool/result surface replacement must rewrite exactly one current node")
    }
    for originalSeq in shadowedSeqs {
        guard let original = read(originalSeq.value), case .toolResult(let originalData) = original.data else {
            throw SessionError.surfaceContract("tool/result surface replacement must target a current tool/result")
        }
        guard case .toolResult(let replacementData) = event.data else { return }
        var originalRest = originalData
        originalRest.message.content = []
        var replacementRest = replacementData
        replacementRest.message.content = []
        if originalRest != replacementRest {
            throw SessionError.surfaceContract("tool/result surface replacement may change only content")
        }
    }
}

/// 保护 surface 第 0 号节点的系统提示词:替换盖住节点 0 且它是 system/message 时,
/// 替换者必须是 system/message 且恰好盖那一个节点;之后的 system 节点没有这层保护
/// (session-store/surface.ts:163-182)。
func assertSystemHeadRewrite(_ event: SessionEvent, nodes: [SessionSeq], startIdx: Int, shadowedSeqs: [SessionSeq], read: (Int) -> SessionEvent?) throws {
    if startIdx != 0 { return }
    guard let head = read(nodes[0].value), case .systemMessage = head.data else { return }
    if event.type != "system/message" || shadowedSeqs.count != 1 {
        throw SessionError.surfaceContract("surface replace: node 0 holds the system prompt and may be rewritten only by a system/message over exactly that node")
    }
}

/// 定位一个替换区间,不改当前折叠状态(session-store/surface.ts:91-112)。
private func replacementRange(_ nodes: [SessionSeq], _ op: SurfaceOp) throws -> (startIdx: Int, endIdx: Int, shadowedSeqs: [SessionSeq]) {
    guard case .replace(let startSeq, let endSeq) = op else { return (0, 0, []) }
    guard let startIdx = nodes.firstIndex(of: startSeq) else {
        throw SessionError.surfaceContract("surface replace: start seq \(startSeq) not found in surface")
    }
    guard let endIdx = nodes.firstIndex(of: endSeq) else {
        throw SessionError.surfaceContract("surface replace: end seq \(endSeq) not found in surface")
    }
    if startIdx > endIdx {
        throw SessionError.surfaceContract("surface replace: start seq \(startSeq) (index \(startIdx)) is after end seq \(endSeq) (index \(endIdx))")
    }
    return (startIdx, endIdx, Array(nodes[startIdx...endIdx]))
}

/// 事件本地的标记校验,不查它在日志或 surface 里的成员(surface.ts:354-369)。
func validateSurfaceMetadata(_ event: SessionEvent) throws -> SurfaceOp? {
    let op = try surfaceOpOf(event)
    if case .replace(let startSeq, let endSeq) = op, startSeq >= event.seq || endSeq >= event.seq {
        throw SessionError.surfaceContract("surface replace at seq \(event.seq): startSeq and endSeq must reference earlier events")
    }
    if op != nil {
        try assertSourceEventReferences(event, shadowedSeqs: [])
    }
    return op
}

/// 在回放边界上校验一条事件并准备原子变换(session-store/surface.ts:184-231)。
/// `events` 是连续事件窗口,`candidates` 是已校验未提交的候选(批量构造种子时同窗可读)。
func planSurfaceEvent(state: SurfaceFoldState,
                      projections: [SessionMessageProjection],
                      event: SessionEvent,
                      expectedSeq: SessionSeq,
                      events: [SessionEvent],
                      baseSeq: SessionLogOffset,
                      candidates: [SessionEvent]) throws -> SurfacePlan? {
    if event.seq != expectedSeq {
        throw SessionError.notContiguous(expected: expectedSeq.value, found: event.seq.value)
    }
    // (Int) -> SessionEvent?:窗口内按下标读,越界落进候选;都不在就返回 nil。
    let read: (Int) -> SessionEvent? = { seq in
        let index = seq - baseSeq.value
        if index >= 0 && index < events.count { return events[index] }
        let candidateIndex = index - events.count
        if candidateIndex >= 0 && candidateIndex < candidates.count { return candidates[candidateIndex] }
        return nil
    }
    let surfaceOp = try validateSurfaceMetadata(event)
    try assertDeveloperHeader(event, read: read)
    if let projection = projections.first(where: { $0.type == event.type }) {
        let context = SessionMessageProjectionContext(
            nodes: state.nodes,
            events: events + candidates,
            baseSeq: baseSeq,
            messages: state.projectedMessages,
        )
        return .project(projection: projection, messages: try projection.project(event, context: context))
    }
    if SessionEventData.messageProjectionEventTypes.contains(event.type) {
        throw SessionError.projectionMissing("session event \"\(event.type)\" requires a message projection; load its owning plugin or supply its projection definition")
    }
    guard let surfaceOp else { return nil }
    if surfaceOp == .append {
        return .append(seq: event.seq)
    }
    let range = try replacementRange(state.nodes, surfaceOp)
    try assertSourceEventReferences(event, shadowedSeqs: range.shadowedSeqs)
    try assertToolResultRewrite(event, shadowedSeqs: range.shadowedSeqs, read: read)
    try assertSystemHeadRewrite(event, nodes: state.nodes, startIdx: range.startIdx, shadowedSeqs: range.shadowedSeqs, read: read)
    guard case .replace(let startSeq, let endSeq) = surfaceOp else { return nil }
    return .replace(seq: event.seq, start: startSeq, end: endSeq,
                    startIdx: range.startIdx, endIdx: range.endIdx, shadowedSeqs: range.shadowedSeqs)
}

/// 提交一个此前已校验的变换;替换时返回替换元数据(session-store/surface.ts:233-269)。
func applySurfacePlan(_ state: inout SurfaceFoldState, _ plan: SurfacePlan?) -> SurfaceFoldReplacement? {
    switch plan {
    case .append(let seq):
        state.nodes.append(seq)
    case .replace(let seq, let start, let end, let startIdx, let endIdx, let shadowedSeqs):
        state.nodes.replaceSubrange(startIdx...endIdx, with: [seq])
        state.replaceGeneration += 1
        state.contentGeneration += 1
        return SurfaceFoldReplacement(seq: seq, start: start, end: end, shadowedSeqs: shadowedSeqs)
    case .project(let projection, let messages):
        for (seq, message) in messages { state.projectedMessages[seq] = message }
        state.usedProjections[ObjectIdentifier(projection)] = projection
        state.contentGeneration += 1
    case nil:
        break
    }
    return nil
}

/// 把一段完整的会话日志回放进规范的 surface 折叠(session-store/surface.ts:271-293)。
/// 冷读(没有运行中的日志)也走这同一对纯函数。
public func foldSurface(_ events: [SessionEvent],
                        projections: [SessionMessageProjection] = []) throws -> SurfaceFoldResult {
    var state = SurfaceFoldState()
    var replacements: [SurfaceFoldReplacement] = []
    for (index, event) in events.enumerated() {
        let plan = try planSurfaceEvent(state: state, projections: projections, event: event,
                                        expectedSeq: try SessionSeq(index), events: events,
                                        baseSeq: try SessionLogOffset(0), candidates: [])
        if let replacement = applySurfacePlan(&state, plan) {
            replacements.append(replacement)
        }
    }
    return SurfaceFoldResult(nodes: state.nodes, replacements: replacements, projectedMessages: state.projectedMessages)
}

// MARK: - 增量 surface

/// 增量的有序 surface 视图与追加边界校验器(session-store/surface.ts:295-446)。
/// 只在 `SessionLog` 的锁内使用;校验与接纳由日志驱动(plan 然后 apply)。
final class SurfaceManager: @unchecked Sendable {
    private var state = SurfaceFoldState()
    /// 借用的活定义;provider 每次现问,登记处的增删即时可见。
    private let projectionsProvider: @Sendable () -> [SessionMessageProjection]

    init(projectionsProvider: @escaping @Sendable () -> [SessionMessageProjection]) {
        self.projectionsProvider = projectionsProvider
    }

    /// 校验下一条候选,不改动已提交的 surface(session-store/surface.ts:317-330)。
    /// 事件还没有进日志,读窗口只含已提交事件;候选互读(种子批量)由种子路径直接调
    /// planSurfaceEvent 完成。
    func validateNext(_ event: SessionEvent, expectedSeq: SessionSeq, log: [SessionEvent]) throws -> SurfacePlan? {
        try assertProjectionsUsable()
        return try planSurfaceEvent(state: state, projections: projectionsProvider(),
                                    event: event, expectedSeq: expectedSeq,
                                    events: log, baseSeq: try SessionLogOffset(0), candidates: [])
    }

    /// 接纳一条已校验的候选(session-store/surface.ts:247-269 的接纳半边)。
    @discardableResult
    func accept(_ plan: SurfacePlan?) -> SurfaceFoldReplacement? {
        applySurfacePlan(&state, plan)
    }

    /// 缓存的消息不能活得比解释它日志的定义更久(session-store/surface.ts:432-445)。
    func assertProjectionsUsable() throws {
        let live = projectionsProvider()
        for used in state.usedProjections.values where !live.contains(where: { ObjectIdentifier($0) == ObjectIdentifier(used) }) {
            throw SessionError.projectionMissing("session message projection \"\(used.type)\" was removed or replaced; restore the session with its owning plugin")
        }
    }

    /// surface 事件序列号,按模型可见顺序。
    var nodes: [SessionSeq] { state.nodes }

    /// 已折叠的位置替换的单调计数。
    var replaceGeneration: Int { state.replaceGeneration }

    /// 已提交的替换与插件消息改动的单调计数。
    var contentGeneration: Int { state.contentGeneration }

    /// 投影出的消息,按原始事件序号。
    var projectedMessages: [SessionSeq: SessionMessage] { state.projectedMessages }

    /// 带全部已提交消息投影的单事件投影。
    func deriveEventMessage(_ event: SessionEvent) -> SessionMessage? {
        SessionCore.deriveEventMessage(event, projectedMessages: state.projectedMessages)
    }
}
