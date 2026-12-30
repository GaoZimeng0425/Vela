import Foundation

// 会话日志本体:对应 DSH core/session/src/index.ts 的 Session 类与 core/session/src/validation.ts
// 的构造期校验(checkSessionLog、validateInheritedCut、acceptSeedEvents、buildSessionHeader 之外的部分)。
// 一条只追加的事件日志是运行时唯一的事实:所有部件调同一个 append;surface、派生历史、
// 请求头与路由快照、工具历史都是它的增量投影。
// 并发模型:一把 NSRecursiveLock 保护事件数组、surface 与全部缓存;append 是同步的——校验、
// 给号、记时刻、入日志、按注册先后同步通知观察者,返回时观察者都已折完这一条。通知期间持锁,
// 并发追加自然串行(DSH 靠 JS 单线程 + entry.appending 达成同一效果,session-store/index.ts:360-426)。
// 锁可重入是给观察者留的:回调在同一线程上拿锁读本日志不会挂起。
//
// 观察者合同(与 DSH `session/event` 对齐后写死,必须遵守):
// - 回调里可以读本日志(读操作拿同一把可重入锁,同线程重入不挂起),拿到的是已含本事件的
//   完整日志与最终 surface(DSH index.ts:64-67 的「observers read the complete committed log」);
// - 不得阻塞,不得再调 append(重入追加被当场拒绝,DSH session-store/index.ts:469 的规矩);
// - 发布期间新增/取消的登记,下一条追加才生效(DSH:回调清单在入日志前解析)。

public final class SessionLog: Sendable {
    // MARK: - 内部状态(全部在 lock 之下)

    /// 主锁:可重入(NSRecursiveLock),只为观察者在回调里读日志留口;重入的 append
    /// 不走这把锁的豁免——它在拿锁之前就被 publishingThread 检查拒绝(session-store/index.ts:469-471)。
    private let lock = NSRecursiveLock()
    /// 重入检测的轻量锁:append 先查「发布线程是不是自己」再拿主锁。
    private let stateLock = NSLock()
    private nonisolated(unsafe) var publishingThread: Thread?
    private nonisolated(unsafe) var logEvents: [SessionEvent] = []
    private nonisolated(unsafe) var observers: [Observer] = []
    private nonisolated(unsafe) var nextObserverID: UInt64 = 0
    /// 整段日志的缓存快照;下一次追加作废(session-store/index.ts:296-312 的 snapshotEvents)。
    private nonisolated(unsafe) var eventsSnapshot: [SessionEvent]?
    /// 正在同步通知观察者的那条事件(session-store/index.ts:220、356-358)。
    private nonisolated(unsafe) var batchPublication: SessionEvent?
    /// requestHeader 的增量折叠缓存(DSH 的 requestHeader 状态定义,session-store/request-header.ts:71-75)。
    private nonisolated(unsafe) var headerFold: EpochHeader?
    private nonisolated(unsafe) var headerFoldSeq = 0
    /// requestContext 的增量折叠缓存(DSH 的 requestContext 状态定义,session-store/request-header.ts:81-85)。
    private nonisolated(unsafe) var contextFold: RequestContext?
    private nonisolated(unsafe) var contextFoldSeq = 0
    /// toolHistory 的增量折叠(session-store/tool-history.ts:309)。
    private let toolHistoryProjection = ToolHistoryProjection()
    private nonisolated(unsafe) var toolHistorySeq = 0
    /// 派生历史缓存,按 contentGeneration 失效(session-store/index.ts:576-604)。
    private nonisolated(unsafe) var derived: [SessionMessage] = []
    private nonisolated(unsafe) var derivedNodes = 0
    private nonisolated(unsafe) var derivedGeneration = 0

    private struct Observer {
        let id: UInt64
        let handler: @Sendable (SessionLog, SessionEvent) -> Void
    }

    /// 写入门禁(DSH 的 store attachment + announcement 状态,session-store/index.ts:81-91、461-473)。
    enum StoreGate {
        /// 独立日志,不经 store,随时可写。
        case independent
        /// store 已登记,创建播报还没完成,只读。
        case awaitingAnnouncement
        /// 播报完成,可写。
        case open
        /// 已被 store 移除;DSH 里 detached 的会话永远不能再写(session-store/index.ts:463-465)。
        case closed
    }

    private nonisolated(unsafe) var gate: StoreGate = .independent

    private let surfaceManager: SurfaceManager

    // MARK: - 头与生命周期

    /// 创建元数据,存储关注点,不进事件日志(session-store/index.ts:228)。
    public let header: SessionHeader
    /// 从分叉父会话继承的前缀长度(session-store/index.ts:230)。
    public let inheritedEventCount: SessionLogOffset
    /// 构造期种子长度(0 表示没有),构造期标记可能占掉它(session-store/index.ts:230)。
    public let firstLiveSeq: SessionLogOffset
    /// 本对象生命周期产生的第一条事件;新分叉含子会话自己的标记与收尾(session-store/index.ts:238)。
    public let firstLifecycleSeq: SessionLogOffset

    /// 会话身份,从头里来(session-store/index.ts:232-234)。
    public var id: SessionId { header.id }

    /// 下一条事件的序号——恒等于日志长度(`seq = log.length` 连续性契约,session-store/index.ts:352-354)。
    public var seq: SessionLogOffset {
        lock.withLock { SessionLogOffset(unvalidated: logEvents.count) }
    }

    /// 正在同步通知观察者的那条事件(session-store/index.ts:356-358)。批式追加没有搬(见文件头注释),
    /// 一次只有一条;观察者在回调里直接拿事件参数,这个属性主要为 API 对齐保留。
    public var currentBatchPublication: SessionEvent? {
        lock.withLock { batchPublication }
    }

    /// 建一条独立日志。给种子就是把已有日志回放或分叉过来(session-store/index.ts:240-255 的 fromData;种子校验在 session-data-persisted/index.ts:34):
    /// 种子按 append 的同一套校验逐条接纳,seq 必须从 0 连续;头的 version/id/createdAt 等
    /// 字段值域逐项查;`isSeeded` 必须带精确的继承前缀长度,种子要么恰好等于前缀,要么在
    /// 切点上带 `session/end-seed { inherited: true }` 标记(validation.ts:425-453)。
    /// 新分叉在自己的切点上补子会话自己的标记;不带 isSeeded 的回放在日志尾补普通标记
    /// (session-store/index.ts:277-281)。
    /// - Parameters:
    ///   - seed: 种子事件;nil 表示没有种子(与空数组不同:空种子也会补普通标记)。
    ///   - header: 创建元数据;nil 合成最小头(version、id、createdAt、isSeeded: false)。
    ///   - inheritedEventCount: 分叉继承前缀长度;isSeeded 时必给。
    ///   - projectionsProvider: 活的消息投影定义,由 store 提供;独立日志为空。
    public init(id: SessionId,
                seed: [SessionEvent]? = nil,
                header suppliedHeader: SessionHeader? = nil,
                inheritedEventCount suppliedInherited: SessionLogOffset? = nil,
                projectionsProvider: @escaping @Sendable () -> [SessionMessageProjection] = { [] }) throws {
        let manager = SurfaceManager(projectionsProvider: projectionsProvider)
        var events: [SessionEvent] = []
        if let seed {
            try Self.acceptSeedEvents(seed, log: &events, surface: manager)
        }
        let checkedHeader = try Self.validateSessionHeader(id, suppliedHeader)
        let inherited = try Self.validateInheritedCut(checkedHeader, hasSeed: seed != nil,
                                                      supplied: suppliedInherited, events: events)
        self.surfaceManager = manager
        self.header = checkedHeader
        self.inheritedEventCount = inherited
        self.firstLiveSeq = SessionLogOffset(unvalidated: events.count)
        self.firstLifecycleSeq = SessionLogOffset(unvalidated: checkedHeader.isSeeded ? inherited.value : events.count)
        self.logEvents = events
        // 子会话的标记与普通标记(session-store/index.ts:277-281):种子在场才补。
        if seed != nil, checkedHeader.isSeeded, Self.needsInheritedSeedMarker(checkedHeader, events, inherited) {
            try append(.sessionEndSeed(SessionEndSeedData(inherited: true)))
        } else if seed != nil, !checkedHeader.isSeeded, events.last?.type != "session/end-seed" {
            try append(.sessionEndSeed(SessionEndSeedData(inherited: nil)))
        }
    }

    // MARK: - 读

    /// 日志第 seq 条事件(session-store/index.ts:291-294)。DSH 已把同步单条读标为弃用,新代码走投影;
    /// 这里为对照与第 3 步持久化保留。
    public func eventAt(seq: SessionSeq) -> SessionEvent? {
        lock.withLock {
            guard seq.value < logEvents.count else { return nil }
            return logEvents[seq.value]
        }
    }

    /// 半开区间 [from, toExclusive) 的事件快照;整段快照缓存复用,直到下一次追加;
    /// 之前返回的快照在后续追加后保持稳定(session-data/data-array.ts:80)。越界按截断处理;
    /// from 缺省从日志头,toExclusive 缺省到当前尾。
    public func snapshotEvents(from: SessionLogOffset? = nil,
                               toExclusive: SessionLogOffset? = nil) -> [SessionEvent] {
        lock.withLock {
            let start = min(from?.value ?? 0, logEvents.count)
            let end = min(toExclusive?.value ?? logEvents.count, logEvents.count)
            guard start <= end else { return [] }
            if start == 0 && end == logEvents.count {
                if let cached = eventsSnapshot { return cached }
                let snapshot = logEvents
                eventsSnapshot = snapshot
                return snapshot
            }
            return Array(logEvents[start..<end])
        }
    }

    /// 继承前缀之后的事件(session-store/index.ts:343-346)。
    public func ownEvents() -> [SessionEvent] {
        snapshotEvents(from: SessionLogOffset(unvalidated: inheritedEventCount.value))
    }

    /// 一个既有事件位置是否在继承前缀之外(session-store/index.ts:348-350)。
    public func isOwnSeq(seq: SessionSeq) -> Bool {
        seq.value >= inheritedEventCount.value && seq.value < self.seq.value
    }

    /// 活 surface 的一次只读快照;定义被移除后读取拒绝(session-store/surface.ts:372-412)。
    public func surface() throws -> SessionSurfaceSnapshot {
        try lock.withLock {
            try surfaceManager.assertProjectionsUsable()
            var systems: [SystemSurfaceNode] = []
            for nodeSeq in surfaceManager.nodes {
                guard nodeSeq.value < logEvents.count,
                      case .systemMessage(let data) = logEvents[nodeSeq.value].data else { continue }
                systems.append(SystemSurfaceNode(seq: nodeSeq, isEmpty: data.message.content.isEmpty))
            }
            return SessionSurfaceSnapshot(nodes: surfaceManager.nodes,
                                          systemNodes: systems,
                                          replaceGeneration: surfaceManager.replaceGeneration,
                                          contentGeneration: surfaceManager.contentGeneration)
        }
    }

    /// 最后一条请求头事件之后生效的 `EpochHeader`——下一笔请求要对照的头;还没有头事件时 nil。
    /// 每条头事件只在首次见到时折一次,逐步读取的代价是 O(新事件)(session-store/index.ts:518-535)。
    public func requestHeader() -> EpochHeader? {
        lock.withLock {
            if headerFoldSeq < logEvents.count {
                headerFold = foldRequestHeader(Array(logEvents[headerFoldSeq...]), from: headerFold)
                headerFoldSeq = logEvents.count
            }
            return headerFold
        }
    }

    /// 最新的路由元数据;第一条 `request/context` 之前 nil。每条事件只折一次(session-store/index.ts:538-552)。
    public func requestContext() -> RequestContext? {
        lock.withLock {
            if contextFoldSeq < logEvents.count {
                for event in logEvents[contextFoldSeq...] {
                    if case .requestContext(let data) = event.data {
                        contextFold = data
                    }
                }
                contextFoldSeq = logEvents.count
            }
            return contextFold
        }
    }

    /// 能力无关的工具历史:初始读重建继承的历史,后续只消费新事件(session-store/tool-history.ts:309)。
    public func toolHistory() throws -> ToolHistory {
        try lock.withLock {
            for event in logEvents[toolHistorySeq...] {
                try toolHistoryProjection.apply(event)
            }
            toolHistorySeq = logEvents.count
            return toolHistoryProjection.snapshot()
        }
    }

    /// 派生 LLM 消息历史:沿 surface 的有序节点走,`deriveEventMessage` 是投影规则。
    /// 纯尾部增长只付 O(新节点);替换或消息投影(contentGeneration 变化)整体重建。
    /// 返回的是本次调用的新数组;之后追加不会改动已返回的数组(session-store/index.ts:306-311)。
    public func deriveMessages() throws -> [SessionMessage] {
        try lock.withLock {
            try surfaceManager.assertProjectionsUsable()
            let nodes = surfaceManager.nodes
            let generation = surfaceManager.contentGeneration
            if generation != derivedGeneration {
                derived = []
                derivedNodes = 0
                derivedGeneration = generation
            }
            for index in derivedNodes..<nodes.count {
                let event = logEvents[nodes[index].value]
                // 空内容的 assistant/message(只承载用量的步)折出 nil,不进历史(session-store/index.ts:595-601)。
                if let message = surfaceManager.deriveEventMessage(event) {
                    derived.append(message)
                }
            }
            derivedNodes = nodes.count
            return derived
        }
    }

    /// 单事件投影,带上全部已提交的消息投影;原事件保持不变(session-store/index.ts:224-226)。
    public func deriveEventMessage(_ event: SessionEvent) throws -> SessionMessage? {
        try lock.withLock {
            try surfaceManager.assertProjectionsUsable()
            return surfaceManager.deriveEventMessage(event)
        }
    }

    // MARK: - 观察者

    /// 登记一个事件观察者,按注册先后同步通知;通知期间持锁,返回前全部通知完。
    /// 回调里可以读本日志(可重入锁),拿到的是已含本事件的完整日志与最终 surface;
    /// 不得阻塞,不得再调 append(重入被拒)。返回的句柄用于注销;
    /// 发布期间注销,本条事件仍会收到(清单早已解析),下一条开始生效。
    public func addEventObserver(_ handler: @escaping @Sendable (SessionLog, SessionEvent) -> Void) -> EventObserverHandle {
        lock.withLock {
            let id = nextObserverID
            nextObserverID += 1
            observers.append(Observer(id: id, handler: handler))
            return EventObserverHandle(session: self, id: id)
        }
    }

    /// 注销一个观察者(模块内由句柄调用)。
    fileprivate func removeEventObserver(id: UInt64) {
        lock.withLock {
            observers.removeAll { $0.id == id }
        }
    }

    /// 注销句柄。句柄对会话是弱引用,会话释放后注销是无操作。
    public struct EventObserverHandle: Sendable {
        private weak var session: SessionLog?
        private let id: UInt64

        init(session: SessionLog, id: UInt64) {
            self.session = session
            self.id = id
        }

        public func cancel() {
            session?.removeEventObserver(id: id)
        }
    }

    /// 在日志的锁内跑一段同步代码。给要把「读别的投影的状态、在本地上算、往日志追加」做成一气呵成的
    /// 调用方用(收件口的写路径):全程只有这一把锁,同一线程可重入——在观察者回调里(已持锁)再进来
    /// 也不会自己等自己。回调里仍不得阻塞;回调里的追加照常受重入拒绝。
    public func withExclusiveAccess<T>(_ body: () throws -> T) rethrows -> T {
        try lock.withLock { try body() }
    }

    // MARK: - 追加

    /// 往日志追加一条事件并同步通知观察者(session-store/index.ts:360-380)。热路径不做 I/O——持久化
    /// 由 store 的 flush 处理器异步缓冲(第 3 步)。事件一旦入日志,追加就算提交:
    /// 观察者的失败改变不了返回值,也不阻止后面的观察者看到同一条已接纳的事件。
    /// 校验逐条照 DSH:载荷无损可 JSON(强类型下只剩 Double 有限与 JSONValue 有限);
    /// payload 级规矩(validateSessionEventData);消息形状(assertMessageEventShape);
    /// surface 合同(surfaceOp 资格与形状、替换定位、sourceEventSeqs、system 头保护、
    /// tool/result 只改内容、developer 头引用)。坏事件在追加现场就拒绝——日志是持久事实,
    /// 不能等落盘时才报错(session-store/index.ts:198-206)。
    /// - Parameters:
    ///   - data: 载荷;产消息的五种事件必须带 surfaceOp,其余事件不许带任何 surface 元数据。
    ///   - surfaceOp: 事件怎么进有序 surface。
    ///   - sourceEventSeqs: 本事件派生自哪些更早事件;assistant/message 禁带。
    /// - Returns: 入日志的那条事件(seq/time 已赋值;值语义,就是入日志的快照)。
    @discardableResult
    public func append(_ data: SessionEventData,
                       surfaceOp: SurfaceOp? = nil,
                       sourceEventSeqs: [SessionSeq]? = nil) throws -> SessionEvent {
        // 重入检测(DSH session-store/index.ts:469-471):一个追加还在发布期,观察者又调 append,当场拒绝。
        // 先查再拿主锁:发布线程持有主锁,别的线程在这里只会等到发布结束,不算重入。
        stateLock.lock()
        let reentrant = publishingThread === Thread.current
        stateLock.unlock()
        if reentrant {
            throw SessionError.reentrantAppend(sessionId: header.id)
        }
        lock.lock()
        defer { lock.unlock() }
        return try appendLocked(data, surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs)
    }

    /// 追加的锁内实现。校验顺序与 DSH session-store/index.ts:362-380 + surface.ts 的 commit 一致:
    /// 无损 JSON → 载荷规矩 → 消息形状 → surface 合同 → 入日志 → 通知。
    private func appendLocked(_ data: SessionEventData,
                              surfaceOp: SurfaceOp?,
                              sourceEventSeqs: [SessionSeq]?) throws -> SessionEvent {
        switch gate {
        case .independent, .open:
            break
        case .awaitingAnnouncement:
            throw SessionError.storeGate("session \"\(id)\" cannot append before session/created completes")
        case .closed:
            throw SessionError.storeGate("session \"\(id)\" cannot append outside a SessionStore")
        }
        let subject = "session event \"\(data.type)\""
        try data.validateLosslessJSON(subject: subject)
        let ignorable: Bool? = {
            if case .plugin = data { return true }
            return nil
        }()
        let event = SessionEvent(seq: SessionSeq(unvalidated: logEvents.count),
                                 time: currentEpochMilliseconds(),
                                 data: data,
                                 ignorable: ignorable,
                                 surfaceOp: surfaceOp,
                                 sourceEventSeqs: sourceEventSeqs)
        try validateSessionEventData(event, subject: "\(subject) at seq \(event.seq)")
        try assertMessageEventShape(event, subject: "\(subject) at seq \(event.seq)")
        let plan = try surfaceManager.validateNext(event, expectedSeq: event.seq, log: logEvents)
        // 回调清单在入日志前解析(DSH session-store/index.ts:484-489)。
        let snapshot = observers
        logEvents.append(event)
        eventsSnapshot = nil
        surfaceManager.accept(plan)
        // 通知期间持锁;publishingThread 立起重入检测的窗口。
        stateLock.lock()
        publishingThread = Thread.current
        stateLock.unlock()
        defer {
            batchPublication = nil
            stateLock.lock()
            publishingThread = nil
            stateLock.unlock()
        }
        batchPublication = event
        for observer in snapshot {
            observer.handler(self, event)
        }
        return event
    }

    // MARK: - 构造期校验(validation.ts)

    private static func isInheritedSeedMarker(_ event: SessionEvent?) -> Bool {
        if case .sessionEndSeed(let data)? = event?.data { return data.inherited == true }
        return false
    }

    /// 新分叉是否必须在继承切点补子会话自己的标记:头是 seeded 且切点上的事件不是带标记的
    /// `session/end-seed`;前缀里更早的祖先标记不算(validation.ts:466-472)。
    static func needsInheritedSeedMarker(_ header: SessionHeader, _ events: [SessionEvent], _ inheritedEventCount: SessionLogOffset) -> Bool {
        guard inheritedEventCount.value <= events.count else { return header.isSeeded }
        return header.isSeeded && !isInheritedSeedMarker(events.indices.contains(inheritedEventCount.value) ? events[inheritedEventCount.value] : nil)
    }

    /// 会话头的值域校验;缺省合成最小头。seedLength 这类多余键在强类型里不存在。
    /// // DSH core/session/src/validation.ts:14-59、85-92
    private static func validateSessionHeader(_ id: SessionId, _ header: SessionHeader?) throws -> SessionHeader {
        let h = header ?? SessionHeader(id: id, createdAt: currentEpochMilliseconds())
        if h.version != SESSION_FORMAT_VERSION {
            throw SessionError.invalidEnvelope("session header version must be \(SESSION_FORMAT_VERSION), got \(h.version)")
        }
        if h.id != id {
            throw SessionError.invalidEnvelope("session header id \"\(h.id)\" does not match session id \"\(id)\"")
        }
        if h.createdAt < 0 {
            throw SessionError.invalidEnvelope("session header createdAt must be a non-negative integer")
        }
        if let cwd = h.cwd, !isAbsolutePath(cwd) {
            throw SessionError.invalidEnvelope("session header cwd must be an absolute path, got \"\(cwd)\"")
        }
        if let depth = h.delegationDepth, depth < 0 {
            throw SessionError.invalidEnvelope("session header delegationDepth must be a non-negative integer")
        }
        return h
    }

    /// POSIX 绝对路径判断(node:isAbsolute 的对应物)。
    private static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/")
    }

    /// 继承切点对头的校验(validation.ts:425-453):seeded 必须有种子和前缀长度;
    /// 未 seeded 前缀长度必须为 0;切点不能越过日志;快照构造下种子要么恰好等于前缀,
    /// 要么在切点带标记;带标记时切点必须是最后一个标记。
    private static func validateInheritedCut(_ header: SessionHeader,
                                             hasSeed: Bool,
                                             supplied: SessionLogOffset?,
                                             events: [SessionEvent]) throws -> SessionLogOffset {
        if header.isSeeded && !hasSeed {
            throw SessionError.invalidEnvelope("seeded session requires an explicit constructor seed")
        }
        if header.isSeeded && supplied == nil {
            throw SessionError.invalidEnvelope("seeded session requires an inherited event count")
        }
        let inheritedEventCount = try SessionLogOffset(supplied?.value ?? 0)
        if !header.isSeeded && inheritedEventCount.value != 0 {
            throw SessionError.invalidEnvelope("unseeded session inherited event count must be 0")
        }
        if inheritedEventCount.value > events.count {
            throw SessionError.invalidEnvelope("session inherited event count exceeds its event log")
        }
        let markedSeed = isInheritedSeedMarker(events.indices.contains(inheritedEventCount.value) ? events[inheritedEventCount.value] : nil)
        if header.isSeeded && inheritedEventCount.value != events.count && !markedSeed {
            throw SessionError.invalidEnvelope("seeded session constructor seed must equal its inherited prefix or mark its inherited cut")
        }
        if markedSeed, events.dropFirst(inheritedEventCount.value + 1).contains(where: { isInheritedSeedMarker($0) }) {
            throw SessionError.invalidEnvelope("session inherited event count must identify the final inherited marker")
        }
        return inheritedEventCount
    }

    /// 种子按 append 的同一套不变式逐条校验:信封、载荷、消息形状、当前 LLM 形状、seq 从 0
    /// 连续,然后过 surface 变换。回放/分叉不能构造出落盘都存不下的活日志
    /// (validation.ts:506-514 的理由)。
    private static func acceptSeedEvents(_ seed: [SessionEvent],
                                         log: inout [SessionEvent],
                                         surface: SurfaceManager) throws {
        for (index, event) in seed.enumerated() {
            let subject = "seed \(event.type) at index \(index)"
            try event.data.validateLosslessJSON(subject: subject)
            if event.seq.value != index {
                throw SessionError.invalidEnvelope("seed event at index \(index) has seq \(event.seq) (expected \(index)); seed must be contiguous from 0")
            }
            try validateSessionEventData(event, subject: subject)
            try assertMessageEventShape(event, subject: subject)
            try assertCurrentLlmShape(event, index: index)
            // 种子被 surface 拒绝时报错带位置前缀(DSH replaySurfaceEvent,session-store/validation.ts:16-26)。
            let plan: SurfacePlan?
            do {
                plan = try surface.validateNext(event, expectedSeq: try SessionSeq(index), log: log)
            } catch {
                throw SessionError.invalidEnvelope("invalid seed event at index \(index): \(error)")
            }
            surface.accept(plan)
            log.append(event)
        }
    }

    // MARK: - store 接线(模块内)

    /// store 登记:进入待播报状态,写入暂停。
    func beginStoreAnnouncement() {
        lock.withLock { gate = .awaitingAnnouncement }
    }

    /// 创建播报完成,写入放开(DSH announcement: 'complete')。只从「等播报」放开:播报期间这场会话已被移出登记处
    /// (门已永久关上)的,不在这里被重新打开——那会让它之后追加的事件只活在内存里、落不了盘
    func storeAnnouncementCompleted() {
        lock.withLock {
            if case .awaitingAnnouncement = gate { gate = .open }
        }
    }

    /// store 移除:永久只读(DSH 把 attachment 置 null,session-store/index.ts:710-719)。
    func storeDetached() {
        lock.withLock { gate = .closed }
    }
}
