import Foundation

// JSONL 会话句柄:对应 DSH session-persistence-jsonl/src/storage.ts 的 JsonlSessionHandle。
// 句柄是单持有者状态,不是共享服务:变更操作串行在一条每句柄的链上(storage.ts:87 的 promise
// chain,这里用一串 Task 排队);读按需重扫产物文件,绝不观察到比本句柄先前读更旧的状态
// (storage.ts:89);路由进来的活跃事件在有界窗口里缓冲,经同一条链排空。
// 并发模型:一把 NSLock 保护全部可变状态(游标、物化位、撕裂尾、primed、写 behind 缓冲);
// 变更链把 append/flush/drain 串行化,读在链外做 I/O、只短暂拿锁核对单调性。

/// 句柄的变更串行链:每个操作排到前一个之后;链本身吞错,等待者各自拿到自己的结果
/// (storage.ts:360-365 的 enqueueChain)。
final class MutationChain: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var tail: Task<Void, Never> = Task {}

    /// 把操作排到链尾并等它结算;返回给调用方的是操作自己的错误。
    func enqueue(_ op: @escaping @Sendable () async throws -> Void) async throws {
        let task: Task<Void, Error> = lock.withLock {
            let predecessor = tail
            let opTask = Task.detached(priority: nil) {
                _ = await predecessor.value
                try await op()
            }
            tail = Task.detached(priority: nil) { _ = await opTask.result }
            return opTask
        }
        try await task.value
    }

    /// 等链上已排队的操作全部结算(吞错)——close 的最终排空靠它停稳。
    func waitUntilQuiescent() async {
        let current = lock.withLock { tail }
        _ = await current.value
    }
}

/// 句柄的可变状态箱(全部在 `JSONLSessionHandle.lock` 之下):写句柄是它的会话唯一的改写者
/// (storage.ts:64-78 的 StorageHandleState)。
public final class JSONLSessionHandle: SessionHandle, @unchecked Sendable {
    public let id: SessionId
    public let header: SessionHeader
    public let access: SessionAccess
    /// 与日志一同存储的分叉继承前缀的精确长度。
    public let inheritedEventCount: SessionLogOffset

    private let backend: JSONLSessionPersistence
    private let chain = MutationChain()
    private let windowMilliseconds: Int64
    private let windowScheduler: any SessionWriteWindowScheduler
    private let writeTiming: SessionWriteTiming

    private let lock = NSLock()
    /// 存储的下一个序号——本句柄知道的逻辑终点。
    nonisolated(unsafe) private var cursor: Int
    /// 会话是否已有持久产物。
    nonisolated(unsafe) private var materialized: Bool
    /// 撕裂尾的截断点,第一次新追加时消费。
    nonisolated(unsafe) private var tornTruncateTo: Int?
    /// 从撕裂尾恢复出的完整事件;第一次变更时持久重写( compression 'none' 的撕裂尾是
    /// 一个不完整的 JSONL 行,没有可恢复的完整记录,恒为空数组)。
    nonisolated(unsafe) private var recoveredTail: [SessionEvent]?
    /// 写 open 带回的已校验存储前缀,第一次追加之前供给读。
    nonisolated(unsafe) private var primed: [SessionEvent]?
    /// 本句柄已观察到的最大日志长度;读的单调性靠它(storage.ts:89)。
    nonisolated(unsafe) private var observedLength: Int
    // 写 behind(storage.ts:90-95)
    nonisolated(unsafe) private var buffered: [Buffered] = []
    /// 递增的窗口代号;`armedWindowID` 是还在等的那一代。到期火对着代号核对——显式排空或
    /// 更新一代已接管时,旧火静默(DSH 的 clearTimeout 的等价物,storage.ts:299-302)。
    nonisolated(unsafe) private var windowCounter: UInt64 = 0
    nonisolated(unsafe) private var armedWindowID: UInt64?
    nonisolated(unsafe) private var drainPaused = false
    nonisolated(unsafe) private var draining: DrainTask?
    nonisolated(unsafe) private var closing: CloseTask?
    nonisolated(unsafe) private var lease: SessionWriteLease?

    /// 写缓冲里的一条:事件,与它进缓冲的时刻(单调毫秒;写得慢的报告从这里量起,写失败放回时原样带着)
    private struct Buffered: Sendable {
        let event: SessionEvent
        let since: Int64
    }

    private final class DrainTask {
        fileprivate var task: Task<Void, Error> = Task {}
    }

    private final class CloseTask {
        fileprivate var task: Task<Void, Error> = Task {}
    }

    init(backend: JSONLSessionPersistence,
         id: SessionId,
         header: SessionHeader,
         access: SessionAccess,
         cursor: Int,
         materialized: Bool,
         inheritedEventCount: SessionLogOffset,
         tornTruncateTo: Int? = nil,
         recoveredTail: [SessionEvent]? = nil,
         primed: [SessionEvent]? = nil,
         lease: SessionWriteLease? = nil,
         windowMilliseconds: Int64,
         windowScheduler: any SessionWriteWindowScheduler,
         writeTiming: SessionWriteTiming) {
        self.backend = backend
        self.id = id
        self.header = header
        self.access = access
        self.cursor = cursor
        self.materialized = materialized
        self.inheritedEventCount = inheritedEventCount
        self.tornTruncateTo = tornTruncateTo
        self.recoveredTail = recoveredTail
        self.primed = primed
        self.lease = lease
        self.observedLength = primed?.count ?? cursor
        self.windowMilliseconds = windowMilliseconds
        self.windowScheduler = windowScheduler
        self.writeTiming = writeTiming
    }

    private func assertOpen(_ operation: String) throws {
        if closing != nil {
            throw SessionPersistenceError.handleClosed(sessionId: id, operation: operation)
        }
    }

    /// 串行一个公开的改写操作:入链前后各查一次 closed(storage.ts:367-374)。
    private func run(_ operation: String, _ op: @escaping @Sendable () async throws -> Void) async throws {
        try assertOpen(operation)
        try await chain.enqueue {
            try self.assertOpen(operation)
            try await op()
        }
    }

    // MARK: - 读

    public func read(offset: Int?, length: Int?) async throws -> [SessionEvent] {
        // closed 拒绝先于参数校验:closed 的句柄无论如何抛 SessionHandleClosedError(storage.ts:122-125)。
        try assertOpen("read")
        if let offset, offset < 0 {
            throw SessionPersistenceError.corruption("read offset must be a non-negative safe integer, got \(offset)")
        }
        if let length, length < 0 {
            throw SessionPersistenceError.corruption("read length must be a non-negative safe integer, got \(length)")
        }
        let start = offset ?? 0
        let maxCount = length ?? Int.max
        let primedSnapshot = lock.withLock { primed }
        if let source = primedSnapshot {
            if access == .write {
                return primedSlice(source, start, maxCount)
            }
            // 读句柄:文件一出现就丢开 primed 读当前文件(storage.ts:139-145)。
            if let path = try backend.resolveCurrentLog(id) {
                lock.withLock { self.primed = nil }
                return try await readCurrent(path, start, maxCount)
            }
            return primedSlice(source, start, maxCount)
        }
        if access == .write, !lock.withLock({ materialized }) {
            // 尚未实体化的写句柄:自己的日志还是空的(storage.ts:147-149)。
            return []
        }
        if let path = try backend.resolveCurrentLog(id) {
            return try await readCurrent(path, start, maxCount)
        }
        if backend.hasPendingSession(id) {
            return []
        }
        throw SessionPersistenceError.notFound(sessionId: id)
    }

    private func primedSlice(_ source: [SessionEvent], _ start: Int, _ maxCount: Int) -> [SessionEvent] {
        lock.withLock { observedLength = max(observedLength, source.count) }
        guard start < source.count else { return [] }
        return Array(source[start..<min(source.count, start &+ maxCount)])
    }

    /// 读当前产物并执行本句柄的单调视图(storage.ts:168-184)。
    private func readCurrent(_ path: String, _ start: Int, _ maxCount: Int) async throws -> [SessionEvent] {
        let source = try backend.readStoredLog(path: path, expectedId: id)
        try lock.withLock {
            if source.events.count < observedLength {
                throw SessionPersistenceError.corruption(
                    "session \"\(id)\": stored log shrank below a previously observed prefix (\(source.events.count) < \(observedLength))")
            }
            observedLength = source.events.count
        }
        guard start < source.events.count else { return [] }
        return Array(source.events[start..<min(source.events.count, start &+ maxCount)])
    }

    // MARK: - 追加与屏障

    public func append(_ events: [SessionEvent]) async throws {
        try assertOpen("append")
        // 检查过的值就是要落盘的值(storage.ts:194-196):Swift 的值语义天然满足,
        // 批次校验(连续性、所有权)在链内做。
        // 排进变更链的时刻:直接追加的事件,慢写报告从这里量起
        let queued = writeTiming.clock.nowMilliseconds()
        try await run("append") {
            try await self.persistContiguous(events, since: [Int64](repeating: queued, count: events.count))
        }
    }

    public func flush() async throws {
        try await run("flush") {
            guard self.access == .write else {
                throw SessionPersistenceError.readOnly(sessionId: self.id, operation: "flush")
            }
            // 已物化就返回:append 已在应答时落盘,这里只剩 materialize-if-needed(storage.ts:211)。
            if self.lock.withLock({ self.materialized }) { return }
            try self.ensureLease()
            try await self.backend.persistHeader(header: self.header, inheritedEventCount: self.inheritedEventCount)
            self.lock.withLock { self.materialized = true }
        }
    }

    public func close() async throws {
        let box: CloseTask = lock.withLock {
            if let existing = closing { return existing }
            let created = CloseTask()
            created.task = Task.detached(priority: nil) { [weak self] in
                guard let self else { return }
                try await self.performClose()
            }
            closing = created
            return created
        }
        // close 幂等、不可取消:首个调用者与后续加入者等同一个结算;等待者的任务被取消
        // 也不会打断排空本体。
        try await box.task.value
    }

    /// 在途关闭的结算;读 open 在读之前等它(index.ts:483、651)。
    var closeCompletion: Task<Void, Error>? {
        lock.withLock { closing?.task }
    }

    private func performClose() async throws {
        var drainFailure: Error?
        // 排空到一次完整循环后缓冲为空(storage.ts:235-244):别的线程可能在 close 等待在途变更时
        // 还往里发事件。链上的每个操作都吞自己的错,排空失败就停下来,稍后与锁释放失败一起报。
        while true {
            do {
                try await drainLive()
            } catch {
                drainFailure = error
                break
            }
            await chain.waitUntilQuiescent()
            if lock.withLock({ buffered.isEmpty }) { break }
        }
        // 排空失败之后链上可能还有在途变更,等它结算。
        await chain.waitUntilQuiescent()
        var failures: [Error] = []
        if let drainFailure {
            failures.append(drainFailure)
        }
        // 进程内的席位无论如何都放:跳过 releaseHandle 会把 id 在本进程里楔死在一把内核可能
        // 已经放掉的锁后面(storage.ts:245-249)。
        if let held = lock.withLock({ lease }) {
            do {
                try held.release()
            } catch {
                failures.append(error)
            }
        }
        backend.releaseHandle(self, materialized: lock.withLock({ materialized }))
        if failures.count > 1 {
            throw SessionAggregateError(
                message: "session \"\(id)\": close failed to drain and to release its write lock",
                errors: failures)
        }
        if let only = failures.first {
            throw only
        }
    }

    // MARK: - 写 behind(活跃路由)

    /// 缓冲一条发布的活跃事件,空闲时开有界批窗口(storage.ts:278-285)。路由安装方是唯一调用方;
    /// 路由不阻塞生产方。窗口只限制有意的批处理等待,不限制排空落盘本身的延迟。
    /// - Parameters:
    ///   - event: 活跃事件(Swift 值语义,天然是持久化自有的副本)。
    ///   - reportBackgroundFailure: 观察到期的排空失败——事件按序保留,自动路径暂停,
    ///     下一次排空重试并响亮拒绝。
    public func enqueueLive(_ event: SessionEvent, reportBackgroundFailure: @escaping @Sendable (Error) -> Void) {
        let since = writeTiming.clock.nowMilliseconds()
        lock.withLock { buffered.append(Buffered(event: event, since: since)) }
        let windowID: UInt64? = lock.withLock {
            if armedWindowID != nil || drainPaused { return nil }
            windowCounter += 1
            armedWindowID = windowCounter
            return windowCounter
        }
        guard let windowID else { return }
        windowScheduler.schedule(afterMilliseconds: windowMilliseconds) { [weak self] in
            guard let self else { return }
            // 到期时还是这一代窗口才排空:显式排空或新一代已接管的场合,等价 clearTimeout 的静默。
            guard self.lock.withLock({ self.armedWindowID == windowID }) else { return }
            do {
                try await self.drainLive()
            } catch {
                reportBackgroundFailure(error)
            }
        }
    }

    /// 经变更链持久排空路由进来的活跃缓冲(storage.ts:292-320):并发的调用加入同一次排空;
    /// 失败把批次按序放回、暂停自动路径,`flush` 重试时响亮拒绝。
    public func drainLive() async throws {
        let box: DrainTask = lock.withLock {
            if let running = draining { return running }
            let created = DrainTask()
            created.task = Task.detached(priority: nil) { [weak self] in
                guard let self else { return }
                defer { self.lock.withLock { self.draining = nil } }
                try await self.drainBuffered()
            }
            draining = created
            return created
        }
        try await box.task.value
    }

    private func drainBuffered() async throws {
        // 清窗口与暂停标记:显式排空重试后台失败留下的批次(storage.ts:299-303)。
        lock.withLock { armedWindowID = nil; drainPaused = false }
        while lock.withLock({ !buffered.isEmpty }) {
            try await chain.enqueue {
                // 只这一次单飞排空会取走缓冲,守卫看到的批次在链轮运行时还在;上一批写盘期间
                // 到达的事件并入下一批,保序(storage.ts:307-318)。
                let batch: [Buffered] = self.lock.withLock {
                    let taken = self.buffered
                    self.buffered = []
                    return taken
                }
                do {
                    try await self.persistContiguous(batch.map(\.event), since: batch.map(\.since))
                } catch {
                    self.lock.withLock {
                        self.buffered = batch + self.buffered
                        self.drainPaused = true
                    }
                    throw error
                }
            }
        }
    }

    // MARK: - 共享的持久追加主体

    /// 连续性、所有权、撕裂尾修复、存储写、状态推进(storage.ts:322-347)。
    private func persistContiguous(_ batch: [SessionEvent], since: [Int64]? = nil) async throws {
        guard access == .write else {
            throw SessionPersistenceError.readOnly(sessionId: id, operation: "append")
        }
        if batch.isEmpty { return }
        try ensureLease()
        let currentCursor = lock.withLock { cursor }
        try assertContiguous(id, batch, currentCursor)
        // 开始写的时刻从修撕裂尾算起:截断与重写都是这一批落盘期间的磁盘写,算进「写盘用了」
        let startedWriting = writeTiming.clock.nowMilliseconds()
        // 待修的撕裂尾先落地再清状态,失败的那步留下,下一次变更重试(storage.ts:329-341):
        // 先截掉撕裂字节;'none' 的撕裂尾没有可恢复的完整记录,recoveredTail 恒空。
        if let torn = lock.withLock({ tornTruncateTo }) {
            try backend.truncateTornTail(header: header, truncateTo: torn)
            lock.withLock { tornTruncateTo = nil }
        }
        if let recovered = lock.withLock({ recoveredTail }) {
            if !recovered.isEmpty {
                let wasMaterialized = lock.withLock { materialized }
                try await backend.persistBatch(
                    header: header, events: recovered,
                    isMaterialized: wasMaterialized, inheritedEventCount: inheritedEventCount)
            }
            lock.withLock { recoveredTail = nil }
        }
        let wasMaterialized = lock.withLock { materialized }
        try await backend.persistBatch(
            header: header, events: batch,
            isMaterialized: wasMaterialized, inheritedEventCount: inheritedEventCount)
        lock.withLock {
            materialized = true
            cursor += batch.count
            primed = nil
            observedLength = cursor
        }
        if let since { reportSlowWrite(batch, since: since, started: startedWriting, written: writeTiming.clock.nowMilliseconds()) }
    }

    /// 一批落盘之后量一次(ADR-0024 4.7 第 8 条的「计时」):最久的那条从进缓冲(直接追加的:排进变更链)到落盘
    /// 超过阈值才报。等分成两段:`started - since` 是开始写之前等的(批窗口、前一批没写完、变更链排队),
    /// `written - started` 是写盘本身(含撕裂尾修复)。锁外调,报告里不得再碰句柄
    private func reportSlowWrite(_ events: [SessionEvent], since: [Int64], started: Int64, written: Int64) {
        guard let report = writeTiming.report, let first = since.min(), written - first > writeTiming.slowAfterMilliseconds,
              let head = events.first, let tail = events.last else { return }
        report("会话 \(id) 的事件 #\(head.seq.value)-#\(tail.seq.value)(\(events.count) 条)等了 \(written - first) ms 才落盘:"
               + "最久的那条 \(started - first) ms 后才开始写,写盘用了 \(written - started) ms")
    }

    /// 第一笔持久写之前拿到跨进程写锁(storage.ts:349-358):open 出来的写句柄在 open 时已持有;
    /// create 的句柄在这里——第一条日志字节发布之前——才拿,拿到后穿过 close,即便实体化失败
    /// 也保持独占,物化中的会话在重试之间不被别人抢。
    private func ensureLease() throws {
        if lock.withLock({ lease != nil }) { return }
        let acquired = try backend.acquireWriteLease(header: header)
        lock.withLock { lease = lease ?? acquired }
    }
}
