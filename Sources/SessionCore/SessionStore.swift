import Foundation

// 会话登记处:对应 DSH core/session/src/index.ts 的 SessionStore 与 core/session/src/fork.ts。
// Cordis 的插件框架管线(enter、announce、Scoped、服务注入)不搬;搬它们的语义:
// 活着的日志的登记与移除通知、创建播报对创建的否决、消息投影的登记、flush 转调持久化
// (持久化是第 3 步,这里只留处理器口子,不落盘)。
// 每场活会话一条 store 条目;被移除的日志永久只读(DSH index.ts:653-655)。

/// 分叉的来源:活日志对象,或它在 store 里的 id(index.ts:813)。
public enum SessionForkSource: Sendable {
    case log(SessionLog)
    case id(SessionId)
}

/// 分叉种子(fork.ts:17-38):取含边界事件的前缀,在切点标记 `session/end-seed { inherited: true }`,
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

/// 内存里的会话登记处(index.ts:815-822)。持久化不在这里实现:agent 生命周期把日志写入器
/// 挂到每场已发布会话的 flush 处理器上,不经生命周期发布的会话不落盘。
public final class SessionStore: Sendable {
    private struct Entry {
        let session: SessionLog
        /// 创建播报已完成;移除时才发 disposed(DSH detachEntered,index.ts:1021)。
        var announced: Bool
    }

    private let lock = NSLock()
    nonisolated(unsafe) private var entries: [SessionId: Entry] = [:]
    nonisolated(unsafe) private var creationOrder: [SessionId] = []
    nonisolated(unsafe) private var counter = 0
    nonisolated(unsafe) private var projections: [SessionMessageProjection] = []
    nonisolated(unsafe) private var creationHandlers: [(id: UInt64, handler: @Sendable (SessionLog) throws -> Void)] = []
    nonisolated(unsafe) private var disposalHandlers: [(id: UInt64, handler: @Sendable (SessionLog) -> Void)] = []
    nonisolated(unsafe) private var flushHandlers: [(id: UInt64, handler: @Sendable (SessionLog) async throws -> Void)] = []
    nonisolated(unsafe) private var eventObservers: [(id: UInt64, handler: @Sendable (SessionLog, SessionEvent) -> Void)] = []
    nonisolated(unsafe) private var nextHandlerID: UInt64 = 0

    public init() {}

    // MARK: - 消息投影的登记(index.ts:827-847)

    /// 已登记的纯解释器;独立回放与分叉用这份借来的定义。
    public var messageProjections: [SessionMessageProjection] {
        lock.withLock { projections }
    }

    /// 登记一个消息投影定义;一种事件类型只有一个定义,重复登记抛错。
    /// 注销后,用过这个定义的会话再读派生历史会拒绝(surface.ts:763-776)。
    public func registerMessageProjection(_ projection: SessionMessageProjection) throws -> SessionStoreRegistration {
        try lock.withLock {
            if projections.contains(where: { $0.type == projection.type }) {
                throw SessionError.invalidPayload("session message projection \"\(projection.type)\" is already registered")
            }
            let id = nextHandlerID
            nextHandlerID += 1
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
    /// (DSH `session/created`,index.ts:50-62)。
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

    /// 移除通知的监听者,失败被包含(DSH `session/disposed`,index.ts:63-71)。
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

    /// store 级事件观察者:之后创建的每场会话都把它接进各自的观察者名单;
    /// 注销只影响之后创建的会话,已接上的不变。
    public func addEventObserver(_ handler: @escaping @Sendable (SessionLog, SessionEvent) -> Void) -> SessionStoreRegistration {
        lock.withLock {
            let id = nextHandlerID
            nextHandlerID += 1
            eventObservers.append((id, handler))
            return SessionStoreRegistration { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.eventObservers.removeAll { $0.id == id } }
            }
        }
    }

    /// 持久化检查点的口子(DSH `session/flush`,index.ts:87-93):flush 时并行叫起全部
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

    /// 建一场 store 持有的活日志:构造、登记、跑创建播报、放开写入(index.ts:884-895)。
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
            entries[sessionId] = Entry(session: session, announced: false)
            creationOrder.append(sessionId)
            return true
        }
        if !reserved {
            throw SessionError.storeGate("session \"\(sessionId)\" already exists")
        }
        session.beginStoreAnnouncement()
        // 播报:同步抛错否决创建(DSH announce,index.ts:1033-1062)。
        let handlers = lock.withLock { creationHandlers }
        do {
            for handler in handlers {
                try handler.handler(session)
            }
        } catch {
            lock.withLock {
                entries.removeValue(forKey: sessionId)
                creationOrder.removeAll { $0 == sessionId }
            }
            session.storeDetached()
            throw error
        }
        lock.withLock { entries[sessionId]?.announced = true }
        session.storeAnnouncementCompleted()
        // store 级事件观察者接进这场会话的名单尾部。
        let observers = lock.withLock { eventObservers }
        for observer in observers {
            _ = session.addEventObserver(observer.handler)
        }
        return session
    }

    /// 查一场活日志(index.ts:1121-1123)。
    public func get(_ id: SessionId) -> SessionLog? {
        lock.withLock { entries[id]?.session }
    }

    /// 全部活日志,按创建顺序;返回新数组,改动不影响登记处(index.ts:1129-1131)。
    public func list() -> [SessionLog] {
        lock.withLock { creationOrder.compactMap { entries[$0]?.session } }
    }

    /// 移除一场活日志:会话永久只读,播报 disposed(失败被包含)。
    /// 创建播报没完成过的条目只删不发(DSH detachEntered + emitDisposed 的规矩)。
    public func remove(_ id: SessionId) {
        let (session, announced) = lock.withLock { () -> (SessionLog?, Bool) in
            guard let entry = entries.removeValue(forKey: id) else { return (nil, false) }
            creationOrder.removeAll { $0 == id }
            return (entry.session, entry.announced)
        }
        guard let session else { return }
        session.storeDetached()
        if announced {
            let handlers = lock.withLock { disposalHandlers }
            for handler in handlers {
                handler.handler(session)
            }
        }
    }

    // MARK: - flush(index.ts:1088-1105)

    /// THE flush 入口:检查点的每请求栅栏、空闲时排空、拆除前排空、读存储前的自清,都从这里走。
    /// 活着才 flush;返回是否有处理器参与,全部结算后抛第一个失败。
    public func flush(_ session: SessionLog) async throws -> Bool {
        let handlers = try lock.withLock { () -> [(id: UInt64, handler: @Sendable (SessionLog) async throws -> Void)] in
            guard entries[session.id] != nil else {
                throw SessionError.storeGate("session \"\(session.id)\" is not live in this store")
            }
            return flushHandlers
        }
        if handlers.isEmpty { return false }
        // 并行叫起全部处理器;失败收集到这里,全部结算后才抛第一个(DSH Promise.allSettled)。
        var failures: [Error] = []
        try await withThrowingTaskGroup(of: Error?.self) { group in
            for handler in handlers {
                group.addTask {
                    do {
                        try await handler.handler(session)
                        return nil
                    } catch {
                        return error
                    }
                }
            }
            for try await failure in group {
                if let failure {
                    failures.append(failure)
                }
            }
        }
        if let failure = failures.first {
            throw failure
        }
        return true
    }

    // MARK: - 分叉(index.ts:1149-1216)

    /// 从一场活日志的精确前缀造一场独立的活子会话。`boundary` 是含边的源事件序号;省略取
    /// 源日志当前最后一条(空源分出空孩子)。开着的尾轮由 `forked` 原因的合成工具结果与
    /// step/turn 收尾关上;已关闭的步与轮原样保留。`inheritedEventCount` 只数复制的源事件,
    /// 不含这些合成收尾。
    @discardableResult
    public func fork(_ source: SessionForkSource,
                     boundary: SessionSeq? = nil,
                     childSessionId: SessionId? = nil) throws -> SessionLog {
        if let childSessionId, get(childSessionId) != nil {
            throw SessionForkError("session \"\(childSessionId)\" already exists", code: .sessionAlreadyExists)
        }
        let liveSource = try resolveForkSource(source)
        let events = liveSource.snapshotEvents()
        let resolved = try forkBoundary(liveSource.id, events, requested: boundary)
        let seed = try resolved.map { try buildForkSeed(events, boundary: $0) } ?? []
        return try create(childSessionId,
                          seed: seed,
                          meta: SessionHeaderMeta(cwd: liveSource.header.cwd, isSeeded: true),
                          inheritedEventCount: SessionLogOffset(unvalidated: (resolved?.value ?? -1) + 1))
    }

    /// 边界校验(index.ts:1168-1201)。非负安全整数由 SessionSeq 类型保证;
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

    /// 解析分叉来源(index.ts:1203-1216):id 必须在 store 里;对象必须就是 store 的活实例。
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
