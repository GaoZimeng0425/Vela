import Foundation

// 活日志与持久化的接线:对应 DSH storage.ts 的 live routing install(:548-583)加句柄的取得。
// DSH 里 agent 生命周期先调 persistence.create 拿到写句柄,再把已发布会话的事件按 id 路由进
// 句柄的写 behind 缓冲;Vela 的组装根把本对象挂到一个 SessionStore 上,四条口子:
// - 创建处理器(DSH 的 session/created):向持久化层要写句柄。这一步是异步的,而创建处理器是
//   同步的——照 DSH 的活缓冲:句柄就绪前先把事件排进绑定缓冲,就绪后按序交给句柄;种子事件
//   (分叉/回放的前缀)在句柄就绪时作为第一批 append(对应 DSH create 的 parentSource 落盘,
//   index.ts:1648)。
// - 事件观察者(DSH 的 session/event):把每条已提交的事件按序交给缓冲,不阻塞日志的 append。
// - flush 处理器(DSH 的 session/flush):排空活跃缓冲再落盘(storage.ts:623-630)。
// - 处置处理器(DSH 的 session/disposed):最后排空并关闭句柄,失败经回调报告(storage.ts:631-637)。
// 挂接点之前创建的会话不归这里管(DSH:没有写者的路由是空操作);要持久化谁,先把绑定挂上。
// 第五条口子是 `attach`:接着写盘上已有的一场(DSH 的 resume,core/agent/src/index.ts:390-396;存储那半在
// session-data-persisted/index.ts:79、111)。
// DSH 的路由只按 id 找写者,续写是「先 open(id, 'write') 占住写者,再发布会话」;这里的新建
// 会话向持久化要的是新句柄,所以续写必须是显式的一步,建活会话也由它来做。

/// 把一个 `SessionStore` 的活日志接到一个 `SessionPersistence` 上:之后创建的每场会话都拿到
/// 一个写句柄,事件经写 behind 缓冲落盘。全部状态在一把锁之下;句柄就绪前后的次序靠单一
/// FIFO 缓冲保证:观察者只进缓冲,泵只从缓冲出,句柄就绪的转换也在同一把锁内完成。
public final class SessionPersistenceBinding: @unchecked Sendable {
    /// 后台失败(到期的排空失败、处置时的最终排空失败、建句柄失败)的报告口;DSH 经 logger
    /// 报警告(storage.ts:619-621、635-637)。nil 时吞掉。
    public typealias BackgroundFailureHandler = @Sendable (SessionId, Error) -> Void

    /// 一场会话的路由状态。@unchecked:全部字段都在 binding 的 stateLock 之下访问。
    private final class LiveRoute: @unchecked Sendable {
        /// 建句柄那一刻日志里的全部事件(分叉/回放种子)。创建播报期间日志不可写
        /// (gate awaitingAnnouncement),这是完整初值,与缓冲恰好衔接、不重不漏。
        let seed: [SessionEvent]
        let inheritedEventCount: SessionLogOffset
        let header: SessionHeader
        // 以下都在 stateLock 之下。
        var creationTask: Task<Void, Never>?
        var handle: (any SessionHandle)?
        var creationFailure: Error?
        /// 建句柄失败后的终止标记:不再缓冲后续事件,失败只报一次,flush 照旧响亮拒绝。
        var failed = false
        var buffer: [SessionEvent] = []
        var pumpScheduled = false
        /// 观察者起的那个在途的泵;泵结束时清。处置与 flush 按它等泵把手里的事件交完。
        var pumpTask: Task<Void, Never>?
        var disposed = false
        var disposalTask: Task<Void, Never>?

        init(seed: [SessionEvent], inheritedEventCount: SessionLogOffset, header: SessionHeader) {
            self.seed = seed
            self.inheritedEventCount = inheritedEventCount
            self.header = header
        }
    }

    /// 一次接续里先拿到手的东西:写句柄,与盘上那场的事件、头、继承前缀长度(含补写的收尾)。
    /// 等着 `store.create` 为同一个 id 发布活会话时被认领。@unchecked:只在 stateLock 之下读写字典。
    final class Attachment: @unchecked Sendable {
        let handle: any SessionHandle
        let events: [SessionEvent]
        let header: SessionHeader
        let inheritedEventCount: SessionLogOffset

        init(handle: any SessionHandle, events: [SessionEvent], header: SessionHeader,
             inheritedEventCount: SessionLogOffset) {
            self.handle = handle
            self.events = events
            self.header = header
            self.inheritedEventCount = inheritedEventCount
        }
    }

    private let store: SessionStore
    private let persistence: any SessionPersistence
    private let onBackgroundFailure: BackgroundFailureHandler?
    private let stateLock = NSLock()
    private nonisolated(unsafe) var routes: [SessionId: LiveRoute] = [:]
    /// 已拿到写句柄、还没被活会话认领的接续,按 id。
    private nonisolated(unsafe) var attachments: [SessionId: Attachment] = [:]
    private nonisolated(unsafe) var registrations: [SessionStoreRegistration] = []

    /// - Parameters:
    ///   - store: 要接线的会话登记处;绑定之后创建的会话才会持久化。
    ///   - persistence: 持久化后端。
    ///   - onBackgroundFailure: 后台失败报告;DSH 的 logger 警告口。
    public init(store: SessionStore, persistence: any SessionPersistence, onBackgroundFailure: BackgroundFailureHandler? = nil) {
        self.store = store
        self.persistence = persistence
        self.onBackgroundFailure = onBackgroundFailure
        registrations.append(store.addCreationHandler { [weak self] session in
            // 接续对不上时这里抛错:store 回滚这次创建,调用方同步拿到错,不留下一场不落盘的活会话。
            try self?.handleCreation(session)
        })
        registrations.append(store.addEventObserver { [weak self] session, event in
            _ = self?.enqueueCommitted(sessionId: session.id, event: event)
        })
        registrations.append(store.addFlushHandler { [weak self] session in
            _ = try await self?.flushSession(session.id)
        })
        registrations.append(store.addDisposalHandler { [weak self] session in
            _ = self?.handleDisposal(sessionId: session.id)
        })
    }

    // MARK: - 创建:要句柄、落种子

    private func handleCreation(_ session: SessionLog) throws {
        let events = session.snapshotEvents()
        // 接续:盘上已有的那场,写句柄在 attach 里先拿到了(DSH 的路由按 id 找写者,这里认接续登记)。
        // 盘上已有的那一段不再重写,路由的「种子」是它之后的事件。
        let attachment = stateLock.withLock { attachments[session.id] }
        let storedCount: Int
        let attachedHandle: (any SessionHandle)?
        if let attachment {
            try Self.assertContinues(attachment, session: session, events: events)
            stateLock.withLock {
                if attachments[session.id] === attachment { attachments.removeValue(forKey: session.id) }
            }
            storedCount = attachment.events.count
            attachedHandle = attachment.handle
        } else {
            storedCount = 0
            attachedHandle = nil
        }
        let route = LiveRoute(seed: Array(events.dropFirst(storedCount)),
                              inheritedEventCount: session.inheritedEventCount,
                              header: session.header)
        // 发布与建句柄任务在同一个临界区里登记:别的线程从 routes 拿到 route 时,creationTask
        // 必已就位——store.flush 落在创建播报期间也要等创建结算,栅栏不空转。
        stateLock.withLock {
            routes[session.id] = route
            route.creationTask = Task { [weak self] in
                await self?.establishHandle(route, attached: attachedHandle)
            }
        }
    }

    /// 接续的核对:要发布的活会话必须是盘上那场的延续——事件以盘上事件开头,头与继承前缀长度
    /// 与盘上存的相同。对不上抛错;接续登记留着,给对得上的那一次。
    static func assertContinues(_ attachment: Attachment, session: SessionLog, events: [SessionEvent]) throws {
        let stored = attachment.events
        let continues = events.count >= stored.count && Array(events.prefix(stored.count)) == stored
            && session.header == attachment.header
            && session.inheritedEventCount == attachment.inheritedEventCount
        if !continues {
            throw SessionPersistenceError.attachMismatch(
                message: "session \"\(session.id)\": the live session does not continue the stored log "
                    + "(its events, header or inherited prefix differ from what is stored)")
        }
    }

    // MARK: - 接续:接着写盘上已有的一场

    /// 接着写盘上已有的一场会话,次序照 DSH 的 resume(core/agent/src/index.ts:390-396、session-data-persisted/index.ts:79):先
    /// `open(id, .write)` 抢到写所有权(同一 id 的并发续写、还活着的同 id 会话都在这一步被拒),
    /// 读全量,`repair` 补的事件(崩溃留下的收尾)经同一个句柄落盘,然后才在 store 里建活会话——
    /// 种子是盘上事件加补写的收尾,头与继承前缀长度取盘上存的。盘上已有的那一段不再重写;活会话
    /// 在种子之后自己补的标记作为第一批追加落盘(DSH 的 appendUnstoredSuffix),之后的事件照常路由。
    /// 接续结算(第一批落盘、路由接管)失败时活会话被撤回、错误抛给调用方,不留下一场不落盘的活会话。
    /// - Parameters:
    ///   - id: 盘上已有、store 里没有的会话 id。
    ///   - repair: 崩溃补收尾;入参是盘上现存的事件,返回要接在它们后面的事件,序号接着日志排。
    ///     缺省不补。
    /// - Returns: 建好的活会话。
    public func attach(_ id: SessionId,
                       repair: (@Sendable (_ persisted: [SessionEvent]) -> [SessionEvent])? = nil) async throws -> SessionLog {
        let handle = try await persistence.open(id, access: .write)
        let attachment: Attachment
        do {
            let persisted = try await handle.read(offset: 0, length: nil)
            let closers = repair?(persisted) ?? []
            if !closers.isEmpty {
                try await handle.append(closers)
            }
            attachment = Attachment(handle: handle, events: persisted + closers, header: handle.header,
                                    inheritedEventCount: handle.inheritedEventCount)
        } catch {
            try? await handle.close()
            throw error
        }
        stateLock.withLock { attachments[id] = attachment }
        do {
            return try await publish(attachment)
        } catch {
            // 活会话没建成或接续没成:路由没接纳这份接续时,句柄由这里收掉,写所有权还给下一次尝试;
            // 接纳了的路由归处置流程管,这里不动它的句柄。
            let adopted = stateLock.withLock { routes[id] != nil }
            if !adopted {
                stateLock.withLock {
                    if attachments[id] === attachment { attachments.removeValue(forKey: id) }
                }
                try? await handle.close()
            }
            throw error
        }
    }

    /// 建活会话并等接续结算:创建处理器认领接续登记,等第一批落盘、路由接管。
    private func publish(_ attachment: Attachment) async throws -> SessionLog {
        let id = attachment.header.id
        let session = try store.create(id, seed: attachment.events, meta: Self.storedMeta(attachment.header),
                                       inheritedEventCount: attachment.inheritedEventCount)
        let route = stateLock.withLock { routes[id] }
        await route?.creationTask?.value
        if let failure = stateLock.withLock({ route?.creationFailure }) {
            store.remove(id)
            throw failure
        }
        return session
    }

    /// 盘上存的头里除 version、id 之外的字段,原样带进新建的活会话(DSH 的 `meta: structuredClone(handle.header)`)。
    private static func storedMeta(_ header: SessionHeader) -> SessionHeaderMeta {
        SessionHeaderMeta(cwd: header.cwd, parentSession: header.parentSession, createdAt: header.createdAt,
                          isSeeded: header.isSeeded, origin: header.origin, delegationDepth: header.delegationDepth,
                          agentPreset: header.agentPreset, vela: header.vela)
    }

    /// 后台建立写句柄:创建、种子落盘,然后接管路由或(已处置时)直接收尾。接续的会话句柄
    /// 已经在手,不再新建。
    private func establishHandle(_ route: LiveRoute, attached: (any SessionHandle)?) async {
        do {
            let handle: any SessionHandle
            if let attached {
                handle = attached
            } else {
                handle = try await persistence.create(
                    header: route.header, inheritedEventCount: route.inheritedEventCount)
            }
            do {
                // 种子作为第一批落盘(index.ts:1648);空种子什么都不做——空会话等到第一条
                // 事件或显式 flush 才实体化(与 DSH `seed === undefined` 的可见性一致)。
                if !route.seed.isEmpty {
                    try await handle.append(route.seed)
                }
            } catch {
                // 种子没落成:释放句柄(未物化的创建者什么都不留),失败原样上报。
                try? await handle.close()
                throw error
            }
            let finalize: (handle: any SessionHandle, buffered: [SessionEvent])? = stateLock.withLock {
                if route.disposed {
                    let buffered = route.buffer
                    route.buffer = []
                    return (handle, buffered)
                }
                route.handle = handle
                // 本任务的泵接管缓冲;在它排空之前观察者只进缓冲,不直接交句柄。
                route.pumpScheduled = true
                return nil
            }
            if let finalize {
                await closeAfterDisposal(handle: finalize.handle, buffered: finalize.buffered, sessionId: route.header.id)
            } else {
                await pumpLoop(route: route)
            }
        } catch {
            // 建句柄失败:这条路由就此终止——缓冲清掉,之后的事件不再缓冲(它们本来就没被
            // 承诺过,会话没有被否决,只是不落盘);失败在这里报一次,后续每次显式 flush
            // 照旧响亮拒绝、报最初的错,不刷屏。
            let report = stateLock.withLock { () -> Bool in
                route.creationFailure = error
                route.failed = true
                route.buffer = []
                return !route.disposed
            }
            if report {
                onBackgroundFailure?(route.header.id, error)
            }
        }
    }

    // MARK: - 事件路由:单一 FIFO 缓冲

    private func enqueueCommitted(sessionId: SessionId, event: SessionEvent) {
        // 返回非 nil 表示走直通:观察者在锁外把事件直接交句柄。
        let direct: (any SessionHandle)? = stateLock.withLock {
            // 处置或建句柄失败的会话:事件就地丢弃,不进缓冲。
            guard let route = routes[sessionId], !route.disposed, !route.failed else { return nil }
            // 句柄还没就绪:只进缓冲,不起泵——就绪时由建句柄的任务接管整段缓冲(establishHandle)。
            // 这里若另起一个空转的泵,它被推迟到那个泵交接途中才运行时,会把「有泵在跑」的标记
            // 清掉,之后的事件便走直通插到还没交完的事件前面,落盘时就乱了序。
            guard let handle = route.handle else {
                route.buffer.append(event)
                return nil
            }
            // 没有在途的泵且缓冲空:直接交句柄,窗口此刻开启——与 DSH 的同步路由同速
            // (storage.ts:618-621)。句柄就绪的转换与泵的排空都在这把锁内完成,直接路径只在
            // 「缓冲空、无泵」时走,先后次序不会乱;其余场合先进 FIFO 缓冲,由泵按序交给句柄。
            if route.buffer.isEmpty, !route.pumpScheduled {
                return handle
            }
            route.buffer.append(event)
            if !route.pumpScheduled {
                // 泵任务在同一个临界区里登记:处置与 flush 从 routes 拿到它时,任务必已就位。
                route.pumpScheduled = true
                route.pumpTask = Task { [weak self] in
                    await self?.pumpLoop(route: route)
                }
            }
            return nil
        }
        if let direct {
            direct.enqueueLive(event) { [weak self] error in
                self?.onBackgroundFailure?(sessionId, error)
            }
        }
    }

    /// 等在途的泵把它手里的事件交完:泵把一批事件从缓冲取走后在锁外逐条交给句柄,期间那些
    /// 事件既不在缓冲里、也还没到句柄。处置与 flush 先过这一关,关句柄或排空时才不会有事件
    /// 留在路上。
    private func settlePumps(_ route: LiveRoute) async {
        while let pump = stateLock.withLock({ route.pumpTask }) {
            await pump.value
        }
    }

    /// 把缓冲里的事件按序交给句柄的写 behind 缓冲。事件到句柄只经过这一条 FIFO:
    /// 句柄就绪的转换也在同一把锁内完成,先后次序不会乱。
    private func pumpLoop(route: LiveRoute?) async {
        guard let route else { return }
        while true {
            let handoff: (handle: any SessionHandle, events: [SessionEvent])? = stateLock.withLock {
                guard let handle = route.handle, !route.buffer.isEmpty else {
                    route.pumpScheduled = false
                    route.pumpTask = nil
                    return nil
                }
                let events = route.buffer
                route.buffer = []
                return (handle, events)
            }
            guard let handoff else { return }
            for event in handoff.events {
                handoff.handle.enqueueLive(event) { [weak self] error in
                    self?.onBackgroundFailure?(route.header.id, error)
                }
            }
        }
    }

    /// 句柄就绪时已处置:缓冲里没交出去的事件也交给句柄,再让 close 最后排空一次。
    private func closeAfterDisposal(handle: any SessionHandle, buffered: [SessionEvent], sessionId: SessionId) async {
        for event in buffered {
            handle.enqueueLive(event) { [weak self] error in
                self?.onBackgroundFailure?(sessionId, error)
            }
        }
        do {
            try await handle.close()
        } catch {
            onBackgroundFailure?(sessionId, error)
        }
    }

    // MARK: - flush 与处置

    private func flushSession(_ sessionId: SessionId) async throws {
        guard let route = stateLock.withLock({ routes[sessionId] }) else { return }
        // 等句柄建立(含种子落盘)与在途的泵结算:调用 flush 之前追加的事件此时都已交到句柄;
        // 建立失败的场次,flush 在这里原样响亮拒绝。
        await route.creationTask?.value
        await settlePumps(route)
        if let failure = stateLock.withLock({ route.creationFailure }) {
            throw failure
        }
        guard let handle = stateLock.withLock({ route.handle }) else { return }
        try await handle.drainLive()
        try await handle.flush()
    }

    private func handleDisposal(sessionId: SessionId) {
        // 处置标记同步落定(锁内):建句柄若还在路上,establishHandle 的收尾分支能看到它,
        // 建好即直接清缓冲、关闭;最终排空与 close 交给后台任务,它同样在锁内登记,
        // waitUntilClosed 不会读到撕开的值。
        stateLock.withLock {
            guard let route = routes[sessionId], !route.disposed else { return }
            route.disposed = true
            route.disposalTask = Task { [weak self] in
                await route.creationTask?.value
                guard let self else { return }
                // 观察者起的泵手里可能还有事件没交到句柄:等它交完再接管缓冲与句柄。
                await self.settlePumps(route)
                let finalize: (handle: any SessionHandle, buffered: [SessionEvent])? = self.stateLock.withLock {
                    let buffered = route.buffer
                    route.buffer = []
                    guard let handle = route.handle else { return nil }
                    route.handle = nil
                    return (handle, buffered)
                }
                if let finalize {
                    await self.closeAfterDisposal(handle: finalize.handle, buffered: finalize.buffered, sessionId: sessionId)
                }
                self.stateLock.withLock {
                    if self.routes[sessionId] === route { self.routes.removeValue(forKey: sessionId) }
                }
            }
        }
    }

    /// 等一场会话的处置收尾(建句柄、种子落盘、最终 close)全部结算。拆库或关窗前用它排空;
    /// 会话不存在立即返回。
    public func waitUntilClosed(_ sessionId: SessionId) async {
        let route = stateLock.withLock { routes[sessionId] }
        await route?.creationTask?.value
        await route?.disposalTask?.value
    }
}
