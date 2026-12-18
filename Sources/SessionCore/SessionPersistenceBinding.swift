import Foundation

// 活日志与持久化的接线:对应 DSH storage.ts 的 live routing install(:548-583)加句柄的取得。
// DSH 里 agent 生命周期先调 persistence.create 拿到写句柄,再把已发布会话的事件按 id 路由进
// 句柄的写 behind 缓冲;Vela 的组装根把本对象挂到一个 SessionStore 上,四条口子:
// - 创建处理器(DSH 的 session/created):向持久化层要写句柄。这一步是异步的,而创建处理器是
//   同步的——照 DSH 的活缓冲:句柄就绪前先把事件排进绑定缓冲,就绪后按序交给句柄;种子事件
//   (分叉/回放的前缀)在句柄就绪时作为第一批 append(对应 DSH create 的 parentSource 落盘,
//   index.ts:460-464)。
// - 事件观察者(DSH 的 session/event):把每条已提交的事件按序交给缓冲,不阻塞日志的 append。
// - flush 处理器(DSH 的 session/flush):排空活跃缓冲再落盘(storage.ts:567-574)。
// - 处置处理器(DSH 的 session/disposed):最后排空并关闭句柄,失败经回调报告(storage.ts:575-581)。
// 挂接点之前创建的会话不归这里管(DSH:没有写者的路由是空操作);要持久化谁,先把绑定挂上。

/// 把一个 `SessionStore` 的活日志接到一个 `SessionPersistence` 上:之后创建的每场会话都拿到
/// 一个写句柄,事件经写 behind 缓冲落盘。全部状态在一把锁之下;句柄就绪前后的次序靠单一
/// FIFO 缓冲保证:观察者只进缓冲,泵只从缓冲出,句柄就绪的转换也在同一把锁内完成。
public final class SessionPersistenceBinding: @unchecked Sendable {
    /// 后台失败(到期的排空失败、处置时的最终排空失败、建句柄失败)的报告口;DSH 经 logger
    /// 报警告(storage.ts:563-565、579-581)。nil 时吞掉。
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

    private let persistence: any SessionPersistence
    private let onBackgroundFailure: BackgroundFailureHandler?
    private let stateLock = NSLock()
    nonisolated(unsafe) private var routes: [SessionId: LiveRoute] = [:]
    nonisolated(unsafe) private var registrations: [SessionStoreRegistration] = []

    /// - Parameters:
    ///   - store: 要接线的会话登记处;绑定之后创建的会话才会持久化。
    ///   - persistence: 持久化后端。
    ///   - onBackgroundFailure: 后台失败报告;DSH 的 logger 警告口。
    public init(store: SessionStore, persistence: any SessionPersistence, onBackgroundFailure: BackgroundFailureHandler? = nil) {
        self.persistence = persistence
        self.onBackgroundFailure = onBackgroundFailure
        registrations.append(store.addCreationHandler { [weak self] session in
            _ = self?.handleCreation(session)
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

    private func handleCreation(_ session: SessionLog) {
        let route = LiveRoute(seed: session.snapshotEvents(),
                              inheritedEventCount: session.inheritedEventCount,
                              header: session.header)
        // 发布与建句柄任务在同一个临界区里登记:别的线程从 routes 拿到 route 时,creationTask
        // 必已就位——store.flush 落在创建播报期间也要等创建结算,栅栏不空转。
        stateLock.withLock {
            routes[session.id] = route
            route.creationTask = Task { [weak self] in
                await self?.establishHandle(route)
            }
        }
    }

    /// 后台建立写句柄:创建、种子落盘,然后接管路由或(已处置时)直接收尾。
    private func establishHandle(_ route: LiveRoute) async {
        do {
            let handle = try await persistence.create(
                header: route.header, inheritedEventCount: route.inheritedEventCount)
            do {
                // 种子作为第一批落盘(index.ts:460-464);空种子什么都不做——空会话等到第一条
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
            // (storage.ts:562-565)。句柄就绪的转换与泵的排空都在这把锁内完成,直接路径只在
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
