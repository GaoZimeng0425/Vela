import Foundation

// 会话登记处:对应 DSH core/session/src/index.ts 的 SessionStore 与 core/session/src/fork.ts。
// Cordis 的插件框架管线(enter、announce、Scoped、服务注入)不搬;搬它们的语义:
// 活着的日志的登记与移除通知、创建播报对创建的否决、消息投影的登记、flush 转调持久化
// (持久化是第 3 步,这里只留处理器口子,不落盘)。
// 每场活会话一条 store 条目;被移除的日志永久只读(DSH session-store/index.ts:463-465)。

/// 分叉的来源:活日志对象,或它在 store 里的 id(拆包前的 core/session/src/index.ts:813;12-01 拆包后 DSH 的 store 不再收分叉来源,分叉从 core/session/src/fork.ts:21-30 的 buildForkSeed 起)。
public enum SessionForkSource: Sendable {
    case log(SessionLog)
    case id(SessionId)
}

/// 分叉种子(fork.ts:21-30):取含边界事件的前缀,在切点标记 `session/end-seed { inherited: true }`,
/// 再用 `forked` 原因关上开放尾(合成的工具错误结果、step/end、turn/end)。已关闭的步与轮
/// 原样保留,含已经缺结果的失败调用。调用方保证边界是已存在的连续 seq。
public func buildForkSeed(_ events: [SessionEvent], boundary: SessionSeq) throws -> [SessionEvent] {
    guard boundary.value < events.count else {
        throw SessionForkError("fork boundary \(boundary) does not exist", code: .invalidBoundary)
    }
    var prefix = Array(events[0...boundary.value])
    prefix.append(SessionEvent(
        seq: SessionSeq(unvalidated: boundary.value + 1),
        time: events[boundary.value].time,
        data: .sessionEndSeed(SessionEndSeedData(inherited: true)),
    ))
    return prefix + openTurnClosers(prefix, cause: .forked)
}

/// 登记句柄:注销即解除。DSH 里这些生命周期绑在 fiber 上;Swift 用显式句柄。
public struct SessionStoreRegistration: Sendable {
    private let cancelAction: @Sendable () -> Void

    init(cancel: @escaping @Sendable () -> Void) {
        self.cancelAction = cancel
    }

    public func cancel() {
        cancelAction()
    }
}

/// 内存里的会话登记处(session-store/index.ts:611-618)。持久化不在这里实现:agent 生命周期把日志写入器
/// 挂到每场已发布会话的 flush 处理器上,不经生命周期发布的会话不落盘。
public final class SessionStore: Sendable {
    private struct Entry {
        let session: SessionLog
        /// 创建播报已经开始(包括正在播报、播报失败);离开登记处时才发 disposed(DSH detachEntered,
        /// session-store/index.ts:718:`announcement !== 'pending'`)。播报从没开始过的条目只删不发。
        var announcementStarted: Bool
        /// 创建播报已完成。
        var announced: Bool
    }

    /// 一个 store 级观察者接进某一场会话的状态:先在锁内占位,接线在锁外完成。
    private enum ObserverAttachment {
        case pending
        case attached(SessionLog.EventObserverHandle)
    }

    /// 登记处的锁。它不与日志的锁嵌套:日志锁内会经 `projectionsProvider` 回到这把锁,所以凡是「拿着
    /// 这把锁再去碰一场会话」的写法都禁止——要碰会话,先在锁内把要用的东西取出来。
    private let lock = NSLock()
    private nonisolated(unsafe) var entries: [SessionId: Entry] = [:]
    private nonisolated(unsafe) var creationOrder: [SessionId] = []
    private nonisolated(unsafe) var counter = 0
    private nonisolated(unsafe) var projections: [SessionMessageProjection] = []
    private nonisolated(unsafe) var creationHandlers: [(id: UInt64, handler: @Sendable (SessionLog) throws -> Void)] = []
    private nonisolated(unsafe) var disposalHandlers: [(id: UInt64, handler: @Sendable (SessionLog) -> Void)] = []
    private nonisolated(unsafe) var flushHandlers: [(id: UInt64, handler: @Sendable (SessionLog) async throws -> Void)] = []
    private nonisolated(unsafe) var eventObservers: [(id: UInt64, handler: @Sendable (SessionLog, SessionEvent) -> Void)] = []
    /// 每个事件观察者已经接进去(或正在接)的会话:同一场只接一次,注销时一并摘掉。
    private nonisolated(unsafe) var observerAttachments: [UInt64: [ObjectIdentifier: ObserverAttachment]] = [:]
    private nonisolated(unsafe) var nextHandlerID: UInt64 = 0

    public init() {}

    // MARK: - 消息投影的登记(session-store/index.ts:622-634)

    /// 已登记的纯解释器;独立回放与分叉用这份借来的定义。
    public var messageProjections: [SessionMessageProjection] {
        lock.withLock { projections }
    }

    /// 登记一个消息投影定义;一种事件类型只有一个定义,重复登记抛错。
    /// 注销后,用过这个定义的会话再读派生历史会拒绝(session-store/surface.ts:432-445)。
    public func registerMessageProjection(_ projection: SessionMessageProjection) throws -> SessionStoreRegistration {
        try lock.withLock {
            if projections.contains(where: { $0.type == projection.type }) {
                throw SessionError.invalidPayload("session message projection \"\(projection.type)\" is already registered")
            }
            projections.append(projection)
            return SessionStoreRegistration { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    self.projections.removeAll { ObjectIdentifier($0) == ObjectIdentifier(projection) }
                }
            }
        }
    }

    // MARK: - 生命周期处理器

    /// 创建播报的监听者:同步按注册先后调用;抛错否决创建并回滚登记
    /// (DSH `session/created`,index.ts:40-52)。
    public func addCreationHandler(_ handler: @escaping @Sendable (SessionLog) throws -> Void) -> SessionStoreRegistration {
        lock.withLock {
            let id = nextHandlerID
            nextHandlerID += 1
            creationHandlers.append((id, handler))
            return SessionStoreRegistration { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.creationHandlers.removeAll { $0.id == id } }
            }
        }
    }

    /// 移除通知的监听者,失败被包含(DSH `session/disposed`,index.ts:53-61)。
    public func addDisposalHandler(_ handler: @escaping @Sendable (SessionLog) -> Void) -> SessionStoreRegistration {
        lock.withLock {
            let id = nextHandlerID
            nextHandlerID += 1
            disposalHandlers.append((id, handler))
            return SessionStoreRegistration { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.disposalHandlers.removeAll { $0.id == id } }
            }
        }
    }

    /// store 级事件观察者:登记时已经活着的会话和之后创建的会话都接。DSH 的 `session/event` 监听在每次
    /// append 现场解析(session-store/index.ts:57-59、404-416),注册晚也收得到已活会话的事件;这里照它。注销两头都摘。
    public func addEventObserver(_ handler: @escaping @Sendable (SessionLog, SessionEvent) -> Void) -> SessionStoreRegistration {
        let (id, existing) = lock.withLock { () -> (UInt64, [SessionLog]) in
            let id = nextHandlerID
            nextHandlerID += 1
            eventObservers.append((id, handler))
            observerAttachments[id] = [:]
            return (id, creationOrder.compactMap { entries[$0]?.session })
        }
        for session in existing {
            attachObserver(id: id, handler: handler, to: session)
        }
        return SessionStoreRegistration { [weak self] in
            guard let self else { return }
            let handles = self.lock.withLock { () -> [SessionLog.EventObserverHandle] in
                self.eventObservers.removeAll { $0.id == id }
                let attachments = self.observerAttachments.removeValue(forKey: id) ?? [:]
                return attachments.values.compactMap { if case .attached(let handle) = $0 { handle } else { nil } }
            }
            for handle in handles {
                handle.cancel()
            }
        }
    }

    /// 把一个 store 级观察者接进一场会话,同一场只接一次。登记时接已有的会话、创建时接新会话,两条路可能
    /// 并发走到同一场:先在锁内占位,只有占到位置的那条真的去接(接的动作在锁外)。注销若落在占位与接上
    /// 之间,这里接完后发现观察者已不在,自己把句柄摘掉。
    private func attachObserver(id: UInt64,
                                handler: @escaping @Sendable (SessionLog, SessionEvent) -> Void,
                                to session: SessionLog) {
        let key = ObjectIdentifier(session)
        let fresh = lock.withLock { () -> Bool in
            guard eventObservers.contains(where: { $0.id == id }) else { return false }
            guard observerAttachments[id]?[key] == nil else { return false }
            observerAttachments[id]?[key] = .pending
            return true
        }
        guard fresh else { return }
        let handle = session.addEventObserver(handler)
        let withdrawn = lock.withLock { () -> Bool in
            // 观察者已注销,或这场会话在接线途中离开了登记处(占位随之摘掉):句柄自己收掉
            guard let attachments = observerAttachments[id], attachments[key] != nil else { return true }
            observerAttachments[id]?[key] = .attached(handle)
            return false
        }
        if withdrawn {
            handle.cancel()
        }
    }

    /// 持久化检查点的口子(DSH `session/flush`,index.ts:77-83):flush 时并行叫起全部
    /// 处理器,全部结算后才抛第一个错误;返回是否有处理器参与。第 3 步的 JSONL 后端从这里接入。
    public func addFlushHandler(_ handler: @escaping @Sendable (SessionLog) async throws -> Void) -> SessionStoreRegistration {
        lock.withLock {
            let id = nextHandlerID
            nextHandlerID += 1
            flushHandlers.append((id, handler))
            return SessionStoreRegistration { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.flushHandlers.removeAll { $0.id == id } }
            }
        }
    }

    // MARK: - 创建与查询

    /// 建一场 store 持有的活日志:构造、登记、跑创建播报、放开写入(session-store/index.ts:666-707、721)。
    /// id 省略时按 `session-<n>` 现造,跳过已占用的;id 已存在抛错。
    /// 创建处理器抛错时回滚:条目删除、会话永久只读,错误原样抛出。
    /// - Parameters:
    ///   - id: 会话身份;nil 由 store 现造。
    ///   - seed: 回放/分叉的种子事件;nil 表示没有种子。空数组也是种子——未 seeded 的空种子
    ///     会在日志尾补普通标记(与 DSH `options.seed: []` 一致)。
    ///   - meta: 调用方提供的头字段;store 补 version/id/createdAt。
    ///   - inheritedEventCount: `meta.isSeeded` 时的精确继承前缀长度。
    @discardableResult
    public func create(_ id: SessionId? = nil,
                       seed: [SessionEvent]? = nil,
                       meta: SessionHeaderMeta? = nil,
                       inheritedEventCount: SessionLogOffset? = nil) throws -> SessionLog {
        // 定 id 与占位:同 id 的并发创建只有第一个占上。
        let sessionId = try lock.withLock {
            if let id {
                if entries[id] != nil { throw SessionError.storeGate("session \"\(id)\" already exists") }
                return id
            }
            var minted: SessionId
            repeat {
                counter += 1
                minted = "session-\(counter)"
            } while entries[minted] != nil
            return minted
        }
        let header = buildSessionHeader(sessionId, meta)
        let session = try SessionLog(id: sessionId, seed: seed, header: header,
                                     inheritedEventCount: inheritedEventCount,
                                     projectionsProvider: { [weak self] in self?.messageProjections ?? [] })
        // 登记 + 待播报,两步都在 store 锁内,防止同 id 抢位;会话自己的锁在此不嵌套拿。
        let reserved = lock.withLock {
            if entries[sessionId] != nil { return false }
            entries[sessionId] = Entry(session: session, announcementStarted: false, announced: false)
            creationOrder.append(sessionId)
            return true
        }
        if !reserved {
            throw SessionError.storeGate("session \"\(sessionId)\" already exists")
        }
        session.beginStoreAnnouncement()
        // 播报:同步抛错否决创建(DSH announce,session-store/index.ts:721-750)。
        let handlers = lock.withLock { () -> [(id: UInt64, handler: @Sendable (SessionLog) throws -> Void)] in
            entries[sessionId]?.announcementStarted = true
            return creationHandlers
        }
        do {
            for handler in handlers {
                try handler.handler(session)
            }
        } catch {
            // 回滚照 DSH(session-store/index.ts:729-750 → 1013-1022):条目删除、会话永久只读,并且发处置通知——
            // 「发布回滚」也算离开登记处(session/disposed 的合同,index.ts:61-62);只有播报从没开始过的条目才不发。
            lock.withLock {
                entries.removeValue(forKey: sessionId)
                creationOrder.removeAll { $0 == sessionId }
            }
            session.storeDetached()
            emitDisposed(session)
            throw error
        }
        lock.withLock { entries[sessionId]?.announced = true }
        // store 级事件观察者接进这场会话的名单尾部,先接完再放开写入:反过来的话,放开到接上之间别的线程
        // 追加的事件不经 store 级观察者(落盘的就是其中之一)
        let observers = lock.withLock { eventObservers }
        for observer in observers {
            attachObserver(id: observer.id, handler: observer.handler, to: session)
        }
        session.storeAnnouncementCompleted()
        return session
    }

    /// 发处置通知(index.ts:61-62:监听器的失败被包含)。
    private func emitDisposed(_ session: SessionLog) {
        let handlers = lock.withLock { disposalHandlers }
        for handler in handlers {
            handler.handler(session)
        }
    }

    /// 查一场活日志(session-store/index.ts:795-797)。
    public func get(_ id: SessionId) -> SessionLog? {
        lock.withLock { entries[id]?.session }
    }

    /// 全部活日志,按创建顺序;返回新数组,改动不影响登记处(session-store/index.ts:799-801)。
    public func list() -> [SessionLog] {
        lock.withLock { creationOrder.compactMap { entries[$0]?.session } }
    }

    /// 移除一场活日志:会话永久只读,播报 disposed(失败被包含)。
    /// 创建播报开始过(正在播报、播报失败都算)才发;从没开始过的条目只删不发(DSH detachEntered,session-store/index.ts:718)。
    public func remove(_ id: SessionId) {
        let (session, started, handles) = lock.withLock { () -> (SessionLog?, Bool, [SessionLog.EventObserverHandle]) in
            guard let entry = entries.removeValue(forKey: id) else { return (nil, false, []) }
            creationOrder.removeAll { $0 == id }
            // 这场会话对象上的 store 级观察者记录一并摘掉(句柄随对象走,在锁外取消)。留着的话,
            // 之后接回同一场是一个新对象,地址迟早落在刚释放的旧对象上,会被当成「已经接过了」而不再接——
            // 那场会话的事件从此不经 store 级观察者(落盘的就是其中之一),还不报错
            let key = ObjectIdentifier(entry.session)
            var handles: [SessionLog.EventObserverHandle] = []
            for observer in Array(observerAttachments.keys) {
                if case .attached(let handle)? = observerAttachments[observer]?[key] { handles.append(handle) }
                observerAttachments[observer]?[key] = nil
            }
            return (entry.session, entry.announcementStarted, handles)
        }
        guard let session else { return }
        session.storeDetached()
        if started {
            emitDisposed(session)
        }
        for handle in handles {
            handle.cancel()
        }
    }

    // MARK: - flush(session-store/index.ts:767-784)

    /// THE flush 入口:检查点的每请求栅栏、空闲时排空、拆除前排空、读存储前的自清,都从这里走。
    /// 活着才 flush;返回是否有处理器参与,全部结算后抛失败里注册最早的那一个(DSH `results.find`)。
    @discardableResult
    public func flush(_ session: SessionLog) async throws -> Bool {
        let handlers = try lock.withLock { () -> [(id: UInt64, handler: @Sendable (SessionLog) async throws -> Void)] in
            // 核对的是实例,不只是 id(DSH liveEntryFor,session-store/index.ts:787-793):同 id 移除后重建,旧实例不能顶着新条目 flush。
            guard let entry = entries[session.id], entry.session === session else {
                throw SessionError.storeGate("session \"\(session.id)\" is not live in this store")
            }
            return flushHandlers
        }
        if handlers.isEmpty { return false }
        // 并行叫起全部处理器;失败带上注册次序收集到这里,全部结算后才抛(DSH Promise.allSettled)。
        var failures: [(order: Int, error: Error)] = []
        try await withThrowingTaskGroup(of: (Int, Error?).self) { group in
            for (order, handler) in handlers.enumerated() {
                group.addTask {
                    do {
                        try await handler.handler(session)
                        return (order, nil)
                    } catch {
                        return (order, error)
                    }
                }
            }
            for try await (order, failure) in group {
                if let failure {
                    failures.append((order, failure))
                }
            }
        }
        if let first = failures.min(by: { $0.order < $1.order }) {
            throw first.error
        }
        return true
    }

    // MARK: - 分叉(session-data/data.ts:355)

    /// 从一场活日志的精确前缀造一场独立的活子会话。`boundary` 是含边的源事件序号;省略取
    /// 源日志当前最后一条(空源分出空孩子)。开着的尾轮由 `forked` 原因的合成工具结果与
    /// step/turn 收尾关上;已关闭的步与轮原样保留。`inheritedEventCount` 只数复制的源事件,
    /// 不含这些合成收尾。`vela`、`parent` 写进新会话的头:上层给它身份(是哪一类会话)、记它从哪一场分出来
    @discardableResult
    public func fork(_ source: SessionForkSource,
                     boundary: SessionSeq? = nil,
                     childSessionId: SessionId? = nil,
                     vela: VelaSessionHeader? = nil,
                     parent: SessionId? = nil) throws -> SessionLog {
        if let childSessionId, get(childSessionId) != nil {
            throw SessionForkError("session \"\(childSessionId)\" already exists", code: .sessionAlreadyExists)
        }
        let liveSource = try resolveForkSource(source)
        let events = liveSource.snapshotEvents()
        let resolved = try forkBoundary(liveSource.id, events, requested: boundary)
        let seed = try resolved.map { try buildForkSeed(events, boundary: $0) } ?? []
        return try create(childSessionId,
                          seed: seed,
                          meta: SessionHeaderMeta(cwd: liveSource.header.cwd, parentSession: parent, isSeeded: true, vela: vela),
                          inheritedEventCount: SessionLogOffset(unvalidated: (resolved?.value ?? -1) + 1))
    }

    /// 边界校验(session-data/data.ts:332)。非负安全整数由 SessionSeq 类型保证;
    /// 越界与不匹配连续 seq 都按 INVALID_BOUNDARY 拒。
    private func forkBoundary(_ sessionId: SessionId,
                              _ events: [SessionEvent],
                              requested: SessionSeq?) throws -> SessionSeq? {
        let lastEvent = events.last
        let boundary: SessionSeq
        if let requested {
            boundary = requested
        } else {
            guard let lastEvent else { return nil }
            boundary = lastEvent.seq
        }
        if boundary.value >= events.count {
            let lastSeq = lastEvent?.seq.description ?? "none"
            throw SessionForkError("fork boundary \(boundary) does not exist in session \"\(sessionId)\" (last seq: \(lastSeq))", code: .invalidBoundary)
        }
        let boundaryEvent = events[boundary.value]
        if boundaryEvent.seq != boundary {
            throw SessionForkError("fork boundary \(boundary) does not match a contiguous event seq in session \"\(sessionId)\"", code: .invalidBoundary)
        }
        return boundary
    }

    /// 解析分叉来源(index.ts:1203-1216,同上已移走):id 必须在 store 里;对象必须就是 store 的活实例。
    private func resolveForkSource(_ source: SessionForkSource) throws -> SessionLog {
        switch source {
        case .id(let id):
            guard let session = get(id) else {
                throw SessionForkError("session \"\(id)\" not found", code: .sessionNotFound)
            }
            return session
        case .log(let session):
            guard let live = get(session.id) else {
                throw SessionForkError("session \"\(session.id)\" not found", code: .sessionNotFound)
            }
            if live !== session {
                throw SessionForkError("session \"\(session.id)\" is not the live store instance", code: .sessionNotLive)
            }
            return session
        }
    }
}
