import Foundation

// 持久化的投影缓存:对应 DSH session/session-projection-cache/src/index.ts 与 spec.ts,
// 落盘布局照出厂 json 后端的 per-record 档(storage-json/src/per-record-unit.ts、format.ts、
// atomic.ts):每场会话一份文档,`<root>/session_projcache/sessions/<id>.json`,内容是
// `{ version, record: { identity, rows } }`——外层的 version 是文档格式的版本戳(json 后端
// serializeRecord 的形状),一份过期或坏掉的文档只作废它自己,不牵连别的会话。
// 缓存是折叠的捷径,绝不是权威:行只是可能过期(`seq` 说它多旧),不会给出错的值。读与写共享
// 同一份内存状态:落盘成功之后才改内存表(写链先落盘、后动内存,index.ts 文件头),所以读
// 绝不会看到盘上有而内存没有的值。每条写路径都是 fail-soft:丢一次写只让下次冷读多折一段。
// 三个强制写点照 DSH:建会话、`turn/end`、会话处置;其间由条数阈值与间隔窗口节流
// (index.ts:59-76 的两个节流参数是部署选择,这里给构造参数,出厂组合的值是 200 条 / 5000 毫秒,
// 见 README.zh.md 的最小配置)。写失败照 DSH 交警告口子(logger.warn 的对应物),事件路径无恙。
// 与 DSH 的语言差异(详见各处注释):
// - DSH 的存储域带着内存表,读是零 I/O 的;这里把「打开时 loadAll + 写成功后改内存」的语义
//   收进本类自己的一张表,读写一律走表,盘只在写链上碰。
// - DSH 的 `write` 在落盘前先 `sessions.flush(session)` 保证日志先于缓存行落定(缓存可以落后
//   于日志,绝不能领先);这里照搬这道栅栏,store 的 flush 处理器还没接(第 3 步)时是无害空转。
// - DSH 靠 JS 单线程让检查点切口天然有序;这里的触发都排成后台任务,切口取在任务里,两次并发
//   落盘的完成序不保证与切口的新旧一致——最坏是旧行盖回新行(缓存更旧),仍满足「绝不领先」。
// 锁的规矩:一把 NSLock 保护内存表、脏簿记与警告口子;落盘经一条 FIFO 写链串行,不在调用线程
// (多半是日志锁内的观察者回调)做任何 I/O——append 的观察者回调里只推进脏计数与排程。

// MARK: - 文档形状(spec.ts 逐键)

/// 文档里的一行(DSH `checkpointRow`,spec.ts:15-21):单元内部状态(纯 JSON)、折到的最后
/// 一条事件序号(空日志 -1,裸数字)、产出的 stateVersion。行绝不是权威:`seq` 说它多旧,
/// `ver` 与活单元的 stateVersion 不一致时读的一方丢掉它,从不迁移。
public struct ProjectionCacheRow: Sendable, Equatable, Codable {
    /// 折出这份状态的单元的 stateVersion。
    public var ver: Int
    /// 折进 `val` 的最后一条事件的 seq;空日志是 -1。
    public var seq: Int
    /// 单元的内部状态,纯 JSON。
    public var val: JSONValue

    public init(ver: Int, seq: Int, val: JSONValue) {
        self.ver = ver
        self.seq = seq
        self.val = val
    }
}

/// 记录绑定的日志身份(DSH `checkpointIdentity`,spec.ts:61-67):会话 id 只是一个槽位,不是
/// 一条生命周期——删除后重建的 id、或缓存活着而存储根被换掉,都不能让旧记录给从无关日志折出的
/// 状态垫底。可选字段是给「先于这些字段存在的准入记录」留的:缺 `formatVersion` 永远不可用
/// (证明不了折叠语义);缺血统字段在读的一方按未分叉解读(spec.ts:45-60)。
public struct ProjectionCacheIdentity: Sendable, Equatable, Codable {
    /// 折这份记录时的会话格式代(`SessionHeader.version`)。
    public var formatVersion: Int?
    /// 创建时刻,非负的 Unix 毫秒。
    public var createdAt: Int64
    /// 创建会话时的工作目录,没有时省略。
    public var cwd: String?
    /// 是否带有分叉继承的前缀;缺省按 false 读。
    public var isSeeded: Bool?
    /// 精确的继承前缀长度;缺省按 0 读。
    public var inheritedEventCount: Int?

    public init(formatVersion: Int? = nil,
                createdAt: Int64,
                cwd: String? = nil,
                isSeeded: Bool? = nil,
                inheritedEventCount: Int? = nil) {
        self.formatVersion = formatVersion
        self.createdAt = createdAt
        self.cwd = cwd
        self.isSeeded = isSeeded
        self.inheritedEventCount = inheritedEventCount
    }
}

/// 一场会话的存量记录(DSH `checkpointRecord`,spec.ts:78-84):日志身份加按投影键索引的
/// 检查点行。每次写整份替换(整值纪律——登记处的检查点永远是完整的每会话切口)。
public struct ProjectionCacheRecord: Sendable, Equatable, Codable {
    public var identity: ProjectionCacheIdentity
    public var rows: [String: ProjectionCacheRow]

    public init(identity: ProjectionCacheIdentity, rows: [String: ProjectionCacheRow]) {
        self.identity = identity
        self.rows = rows
    }

    /// zod 模式的值域(Int 已是安全整数,只剩非负与 -1 下限;spec.ts:27-28、62-66)。
    func isValid() -> Bool {
        guard identity.createdAt >= 0,
              identity.formatVersion.map({ $0 >= 0 }) ?? true,
              identity.inheritedEventCount.map({ $0 >= 0 }) ?? true else { return false }
        for row in rows.values where row.ver < 0 || row.seq < -1 { return false }
        return true
    }
}

/// 盘上的一份文档(json 后端 `serializeRecord` 的包装,format.ts:92-103)。
struct ProjectionCacheDocument: Sendable, Equatable, Codable {
    var version: Int
    var record: ProjectionCacheRecord
}

// MARK: - 时钟口子

/// 间隔触发用的时钟(DSH `setTimeout` 的可注入对应物):生产给墙钟,测试给可手拨的钟,
/// 节流窗口不用真等。绝对期限的形状:武装时刻(单调毫秒)在排程处定死,恢复早晚不影响
/// 何时到期。
public protocol ProjectionCacheClock: Sendable {
    /// 当前单调毫秒读数。
    func nowMilliseconds() -> Int64
    /// 睡到单调毫秒 `deadline` 后返回;被取消时尽早返回(取消由调用方自己观测)。
    func sleep(untilMilliseconds deadline: Int64) async throws
}

/// 墙钟实现:ContinuousClock 的毫秒适配(单调,起点是本对象创建那一刻)。
public struct ProjectionCacheWallClock: ProjectionCacheClock {
    private let clock = ContinuousClock()
    private let start: ContinuousClock.Instant

    public init() {
        start = clock.now
    }

    public func nowMilliseconds() -> Int64 {
        let (seconds, attoseconds) = (clock.now - start).components
        return seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }

    public func sleep(untilMilliseconds deadline: Int64) async throws {
        try await clock.sleep(until: start.advanced(by: .milliseconds(deadline)))
    }
}

// MARK: - 缓存服务

/// 持久化的投影缓存(DSH `SessionProjectionCache` 服务,index.ts:109-317):构造时打开目录、
/// 装载存量记录、接上 store 的三条线(建会话、每条事件、会话处置),读一律走内存表(零盘读),
/// 写走串行写链(先落盘、后改内存)。每个公开类型都是 Sendable。
public final class SessionProjectionCache: Sendable {
    /// 文档格式的版本戳:与 Vela 会话日志的第一版对齐取 1。过期版本戳的文档读作不存在,
    /// 从不迁移(DSH 域的 version + per-record 版本门,spec.ts:110-117)。
    private static let documentVersion = 1

    private let registry: SessionProjectionRegistry
    private let store: SessionStore
    /// 会话文档目录:`<root>/session_projcache/sessions/`。根目录由调用方给,不写死任何路径。
    private let sessionsDir: URL
    private let writeEveryEvents: Int
    private let writeIntervalMilliseconds: Int64
    private let clock: any ProjectionCacheClock
    private let writeChain = WriteChain()

    /// 主锁:保护内存表、脏簿记与警告口子。嵌套次序只有 日志锁 → 本锁 一条方向,本锁内绝不
    /// 去调日志、登记处或 store 的方法(要用的先在锁外取好),避免与热驱动互相等锁。
    private let lock = NSLock()
    private nonisolated(unsafe) var records: [SessionId: ProjectionCacheRecord]
    /// 按会话对象存(DSH 的 `Map<Session, DirtyState>`,index.ts:115):同 id 移除后重建的新会话
    /// 与旧会话的收尾写各记各的,旧会话晚到的写不会清掉新会话的计数与计时器。
    private nonisolated(unsafe) var dirty: [ObjectIdentifier: DirtyState] = [:]
    private nonisolated(unsafe) var warningHandler: (@Sendable (String) -> Void)?
    /// 缓存行值自由文本的抹除器(构造参数);nil 原样
    private let textRedactor: (@Sendable (String) -> String)?

    /// 每会话的写 behind 簿记(只给活会话;处置时清掉;DSH DirtyState,index.ts:93-98)。
    private struct DirtyState {
        /// 这份簿记属于哪个会话对象;地址被别的新对象复用时算没有。
        weak var session: SessionLog?
        /// 上一次落盘以来已提交的事件数。
        var pending: Int = 0
        /// 间隔触发:干净写之后的第一条脏事件武装,写的时候撤掉。
        var timer: Task<Void, Never>?
    }

    /// - Parameters:
    ///   - registry: 投影登记处;取行、定尾读起点、行可用性判定都经它。
    ///   - store: 会话登记处;三条接线(创建/事件/处置)接在它上面。
    ///   - root: 缓存根目录;文档放在 `<root>/session_projcache/sessions/`,目录 0700、文件 0600。
    ///   - writeEveryEvents: 两个强制点之间凑满多少条已提交事件就强制落一次盘。
    ///   - writeIntervalMilliseconds: 两个强制点之间脏检查点最长可以不写的时间。
    ///   - clock: 间隔触发用的时钟。
    ///   - warningHandler: 警告的去处。**接线时必须传**:装载告警、fail-soft 落盘失败、冷读写回
    ///     失败都只走这个口子(DSH 一律走 logger.warn),不传就是静默丢弃。
    ///   - textRedactor: 落盘前对缓存行值里自由文本的抹除器(nil 原样),与 JSONL 同一份(ADR-0033 第 12 节)。
    ///     切回与回填读的就是这份文档,不抹的话日志里抹掉的密钥从这里又回来。
    public init(registry: SessionProjectionRegistry,
                store: SessionStore,
                root: URL,
                writeEveryEvents: Int = 200,
                writeIntervalMilliseconds: Int64 = 5000,
                clock: any ProjectionCacheClock = ProjectionCacheWallClock(),
                warningHandler: (@Sendable (String) -> Void)? = nil,
                textRedactor: (@Sendable (String) -> String)? = nil) throws {
        precondition(writeEveryEvents >= 1 && writeIntervalMilliseconds >= 1,
                     "session projection cache: writeEveryEvents and writeIntervalMs must be at least 1")
        self.registry = registry
        self.store = store
        self.writeEveryEvents = writeEveryEvents
        self.writeIntervalMilliseconds = writeIntervalMilliseconds
        self.clock = clock
        self.textRedactor = textRedactor
        let sessions = root.appendingPathComponent("session_projcache", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.sessionsDir = sessions
        self.records = [:]
        self.warningHandler = warningHandler
        // 装载告警在构造期就发(坏记录挪备份等),所以口子做成构造参数:装载时接得上的只有它。
        var loaded: [SessionId: ProjectionCacheRecord] = [:]
        var loadWarnings: [String] = []
        Self.loadAll(into: &loaded, warnings: &loadWarnings, directory: sessions)
        self.records = loaded
        for message in loadWarnings {
            warning(message)
        }

        // 建会话是第一个强制点(index.ts:247-254):从不开口的会话(分叉的孩子带着祖先派生的
        // 种子值,比如标题)也要有第一行,否则崩溃或被 store 留活着的分叉,种子值在冷列表上读不到。
        _ = store.addCreationHandler { [weak self] session in
            self?.scheduleFlush(session, trigger: "create")
        }
        // 每条已提交事件推进脏计数;turn/end 是强制点(多数读想要的那份耐久值是轮终值),
        // 条数与间隔节流轮内的流(index.ts:226-232)。
        _ = store.addEventObserver { [weak self] session, event in
            self?.noteEvent(session, event)
        }
        // 处置是最后一个强制点(live-to-cold,index.ts:256-264):最后一次落盘后清掉脏簿记。
        _ = store.addDisposalHandler { [weak self] session in
            guard let self else { return }
            self.scheduleFlush(session, trigger: "detach")
            self.markClean(session)
            self.forgetDirty(session)
        }
    }

    /// 设警告的去处(DSH `ctx.logger.warn`):收现成的消息文本,含失败点、会话与原因。nil 只包含。
    public func setWarningHandler(_ handler: (@Sendable (String) -> Void)?) {
        lock.withLock { warningHandler = handler }
    }

    // MARK: - 读(全部走内存表,零盘读)

    /// 零 I/O 的列举读(DSH `getProjectionsFromCache`,session-projection/index.ts:628-647):只凭会话头对身份——列举面
    /// 拿到的身份就是头能作证的那份(格式代 + createdAt + cwd + isSeeded),不含继承切点:同一
    /// 格式代内切点在分叉时写死,区分不了其他字段区分不了的生命周期,而视图从不播种折叠
    /// (index.ts:147-157)。`asOfSeq` 是被服务各行里最低的水位;没有任何可用行时 nil(DSH 的这条规矩在
    /// session-data/state.ts:296-312 的 `decodeCheckpoint`)。
    public func cachedSnapshot(_ meta: SessionHeader, keys: Set<String>? = nil) -> ProjectionSnapshot? {
        let expected = Self.lifecycleIdentityOf(meta)
        guard let record = lock.withLock({ records[meta.id] }),
              Self.currentLifecycleMatches(record.identity, expected) else { return nil }
        return viewRecord(record, id: meta.id, keys: keys)
    }

    /// 把选中的行折成一个绑在最低服务水位上的块(DSH `getProjectionsFromCache` 里折行的那段,session-projection/index.ts:633-646):
    /// 版本与模式都过得去的键才进块;水位是这份存量记录自己的位置。视图函数自己抛错
    /// (程序错误)时兜成「无可用行」并发警告——DSH 算视图时不兜(index.ts:661-700:
    /// `viewSchema.parse` 的失败只在 finally 里先把已收集的变更发出去,然后照抛);缓存不是权威,错误仍会在登记处的
    /// 权威读路径上冒出来,这里不让列举读因为一份派生数据而失败。
    private func viewRecord(_ record: ProjectionCacheRecord,
                            id: SessionId,
                            keys: Set<String>?) -> ProjectionSnapshot? {
        let values: [String: JSONValue]
        do {
            values = try registry.viewCheckpoint(Self.checkpointRows(record.rows), keys: keys)
        } catch {
            warning("session projection cache: cached views for \"\(id)\" are unusable (cache is not authoritative): \(error)")
            values = [:]
        }
        var asOfSeq: Int?
        for (key, row) in record.rows where values[key] != nil {
            asOfSeq = min(asOfSeq ?? Int.max, row.seq)
        }
        guard let asOfSeq else { return nil }
        return ProjectionSnapshot(asOfSeq: asOfSeq, values: values)
    }

    /// 冷读(DSH 的 `restoreFromCheckpoint`,session-data/state.ts:316-345,同一个读法):身份核对过的缓存行垫底,从
    /// `restoreFloor` 给的起点读存档日志的尾部接着折——「缓存状态 + 尾部重放 + view」的那一条
    /// 读配方(session-projection README 的 read recipe)。缓存从不自己读日志:`readTail(from)`
    /// 由调用方供给,必须返回从 seq `from` 起、连续的事件切片。刷新出的检查点写回(fail-soft、
    /// fire-and-forget),第一次冷读造出行、以后的冷读有行可垫。日志缩水到行水位之下(排空有遗漏、
    /// 存量日志被截短)时行不可用,登记处在 `baseSeq > 0` 下抛错:这里从头整段重读一遍——行可用性
    /// 在整段日志上逐行判定,越过日志尾的行丢弃、该单元从初态整段重折,这正是 DSH 恒以整段日志
    /// 冷读的语义(session-data/state.ts:318-327,它的注释把这条叫作 anchored floor 兜住的预期情形);回写照常,
    /// 领先的坏行就此自愈。
    public func coldSnapshot(meta: SessionHeader,
                             inheritedEventCount: SessionLogOffset,
                             readTail: (_ from: SessionLogOffset) throws -> [SessionEvent]) throws -> ProjectionSnapshot {
        let identity = try identityOf(meta, inheritedEventCount)
        let checkpoint = Self.checkpointRows(recordFor(meta.id, expected: identity)?.rows ?? [:])
        let floor = registry.restoreFloor(checkpoint) ?? SessionLogOffset(unvalidated: 0)
        let restored: ProjectionRestoreResult
        do {
            restored = try registry.restore(checkpoint, events: try readTail(floor), baseSeq: floor,
                                            header: meta, inheritedEventCount: inheritedEventCount)
        } catch where floor.value > 0 {
            let zero = SessionLogOffset(unvalidated: 0)
            restored = try registry.restore(checkpoint, events: try readTail(zero), baseSeq: zero,
                                            header: meta, inheritedEventCount: inheritedEventCount)
        }
        let id = meta.id
        let writeBack = restored.checkpoint
        Task { [weak self] in
            guard let self else { return }
            do {
                try await put(id, identity: identity, rows: writeBack)
            } catch {
                // DSH index.ts:284-291:写回失败只发警告,缓存保持陈旧,下次冷读多折一段。
                warning("session projection cache: cold-read write-back for \"\(id)\" failed (cache stays stale): \(error)")
            }
        }
        return restored.snapshot
    }

    /// 给备好的会话装投影格,不再读一次持久化(DSH 的 `restoreFromCheckpoint`,session-data/state.ts:316-345):
    /// 身份核对过的行垫底,供给的精确日志把每个单元推到观测切口;行坏了从精确日志重折——
    /// 缓存行是一次性的派生数据,陈旧的模式不能让有效的会话读不出来。逻辑观测里可能含还没
    /// 落盘的恢复事件,所以这里不写检查点。
    public func hydratePrepared(_ session: SessionLog, events: [SessionEvent]) throws -> ProjectionSnapshot {
        let identity = try identityOf(session.header, session.inheritedEventCount)
        let baseSeq = SessionLogOffset(unvalidated: 0)
        guard let record = recordFor(session.id, expected: identity) else {
            return try registry.hydrate(session, checkpoint: [:], events: events, baseSeq: baseSeq)
        }
        do {
            return try registry.hydrate(session, checkpoint: Self.checkpointRows(record.rows), events: events, baseSeq: baseSeq)
        } catch {
            return try registry.hydrate(session, checkpoint: [:], events: events, baseSeq: baseSeq)
        }
    }

    /// 身份核对通过的存量记录;不匹配(或没有)当不存在(DSH `recordFor`,index.ts:129-145)。
    private func recordFor(_ id: SessionId, expected: ProjectionCacheIdentity) -> ProjectionCacheRecord? {
        guard let record = lock.withLock({ records[id] }) else { return nil }
        return Self.identityMatches(record.identity, expected) ? record : nil
    }

    // MARK: - 写

    /// 立刻给一场活会话落一次检查点(DSH `write`,index.ts:186-222)。不是 fail-soft——
    /// fail-soft 的路径(`flushSoft`)自己兜住。切口在本调用里现取(状态是活引用,取的就是
    /// 此刻的完整切口),然后:
    /// 1. 清脏簿记(写已在路上,排着的重复写没有意义);
    /// 2. 落盘栅栏:会话还在 store 里就先 flush 它——日志先落定,缓存行才落地。崩溃可以让缓存
    ///    落后于日志(多折一段尾),绝不能让缓存领先(折出了存量日志里没有的幻影值);
    /// 3. 整份替换该会话的记录。
    public func write(_ session: SessionLog) async throws {
        let rows = try registry.checkpoint(session)
        markClean(session)
        if let live = store.get(session.id), live === session {
            _ = try await store.flush(session)
        }
        try await put(session.id, identity: identityOf(session.header, session.inheritedEventCount), rows: rows)
    }

    /// 一次 fail-soft 的落盘(DSH `flushSoft`,index.ts:279-290):失败只发警告,缓存保持
    /// 陈旧,下一次写自愈;错误绝不沿事件路径上抛。
    private func flushSoft(_ session: SessionLog, trigger: String) async {
        do {
            try await write(session)
        } catch {
            warning("session projection cache: \(trigger) write for \"\(session.id)\" failed (cache stays stale): \(error)")
        }
    }

    /// 排一次后台落盘(强制点与阈值触发都走这里;DSH 的 `void this.flushSoft(...)`):
    /// 切口与 I/O 都在任务里取,调用线程(多半在日志锁内)只付排程的代价。
    private func scheduleFlush(_ session: SessionLog, trigger: String) {
        Task { [weak self] in
            guard let self else { return }
            await self.flushSoft(session, trigger: trigger)
        }
    }

    /// 清一场会话的脏簿记(DSH `markClean`,index.ts:292-301):它的检查点正在写,计数归零、
    /// 已武装的间隔计时器撤掉。只动这个会话对象自己的簿记。
    private func markClean(_ session: SessionLog) {
        lock.withLock {
            guard var state = dirtyState(of: session) else { return }
            state.pending = 0
            state.timer?.cancel()
            state.timer = nil
            dirty[ObjectIdentifier(session)] = state
        }
    }

    /// 会话处置后去掉它的脏簿记,顺手清掉会话对象已经释放的那些(不在 store 里的会话没有
    /// 处置通知,靠这里收)。
    private func forgetDirty(_ session: SessionLog) {
        lock.withLock {
            if dirtyState(of: session) != nil {
                dirty[ObjectIdentifier(session)] = nil
            }
            dirty = dirty.filter { $0.value.session != nil }
        }
    }

    /// 一场会话的脏簿记;必须在本锁内调。这个地址已经被别的新对象复用时算没有。
    private func dirtyState(of session: SessionLog) -> DirtyState? {
        guard let state = dirty[ObjectIdentifier(session)], state.session === session else { return nil }
        return state
    }

    /// 事件观察者的入口:只动簿记与排程,不做 I/O、不折叠(见文件头锁的规矩)。
    private func noteEvent(_ session: SessionLog, _ event: SessionEvent) {
        if event.type == "turn/end" {
            scheduleFlush(session, trigger: "turn/end")
            return
        }
        lock.withLock {
            var state = dirtyState(of: session) ?? DirtyState(session: session)
            state.pending += 1
            if state.pending >= writeEveryEvents {
                dirty[ObjectIdentifier(session)] = state
                scheduleFlush(session, trigger: "count threshold")
                return
            }
            if state.timer == nil {
                // 期限在武装时刻定死(DSH 的 setTimeout 记下当时刻 + 间隔):任务起跑的早晚
                // 不改变到期点。首个脏事件武装,干净写之后重新武装(README 的粗粒度控制)。
                // 任务强持有会话(DSH 的闭包同样持有):缓存比会话活得久时,会话最多被扣到这个
                // 窗口到期为止,封顶就是一个间隔。
                let deadline = self.clock.nowMilliseconds() + self.writeIntervalMilliseconds
                state.timer = Task { [weak self, clock = self.clock] in
                    try? await clock.sleep(untilMilliseconds: deadline)
                    guard let self, !Task.isCancelled else { return }
                    await self.flushSoft(session, trigger: "interval")
                }
            }
            dirty[ObjectIdentifier(session)] = state
        }
    }

    /// 整份替换一场会话的存量记录(DSH `put`,index.ts:303-310):经写链先落盘、后改内存。
    /// 行进文档前已是无损 JSON(登记处的检查点把状态编码成 JSONValue,做不到当场抛)。
    private func put(_ id: SessionId, identity: ProjectionCacheIdentity, rows: ProjectionCheckpoint) async throws {
        // 缓存文档与日志同一套抹除(ADR-0033 第 12 节):折好的状态里的自由文本按键名替换;
        // 切回的回填与列表读的就是这份文档,不抹的话日志里抹掉的密钥从这里又回来
        let prepared: ProjectionCheckpoint
        if let redactor = textRedactor {
            prepared = rows.mapValues {
                ProjectionCheckpointRow(ver: $0.ver, seq: $0.seq, val: SessionStateRedaction.redacting($0.val, redactor))
            }
        } else {
            prepared = rows
        }
        let record = ProjectionCacheRecord(identity: identity, rows: Self.cacheRows(prepared))
        let data = try Self.encodeDocument(ProjectionCacheDocument(version: Self.documentVersion, record: record))
        let path = try Self.recordPath(directory: sessionsDir, id: id)
        let task = writeChain.enqueue {
            try Self.writeAtomic(path: path.path, data: data)
            self.lock.withLock { self.records[id] = record }
        }
        try await task.result.get()
    }

    // MARK: - 写链

    /// 串行写链(DSH 存储域的写链):全部落盘排成 FIFO、一次一个;前一个结算(成败都算)后
    /// 才开始下一个,读的内存表只在落盘成功后变更——读绝不会看到盘上有而内存没有的值。
    private final class WriteChain: @unchecked Sendable {
        private let lock = NSLock()
        private var tail: Task<Void, Never> = Task {}

        @discardableResult
        func enqueue(_ work: @escaping @Sendable () async throws -> Void) -> Task<Void, Error> {
            lock.lock()
            defer { lock.unlock() }
            let previous = tail
            let task = Task<Void, Error> {
                await previous.value
                try await work()
            }
            // 链尾吞掉错误,只取完成时序;错误由返回的 task 的等待方观察。
            tail = Task<Void, Never> { _ = await task.result }
            return task
        }
    }

    // MARK: - 装载与落盘(per-record 档)

    /// 打开时把存量文档全部装进内存表(per-record-unit.ts 的 `loadAll`:目录就是状态,坏掉或
    /// 过期的文档读作不存在,一份牵连不了别的)。键必须路径安全(`[a-zA-Z0-9_-]+`,
    /// per-record-unit.ts:19);未接受的版本戳丢弃不迁移(format.ts parseRecord 的合同);
    /// 结构过不了模式校验的记录挪到 `<id>.json.bak.<时间戳>` 之外、发警告,本场会话按未缓存
    /// 服务——冷读会重建并重写(spec.ts:104-108 的 backup-and-skip)。
    private static func loadAll(into records: inout [SessionId: ProjectionCacheRecord],
                                warnings: inout [String],
                                directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard file.pathExtension == "json" else { continue }
            let key = file.deletingPathExtension().lastPathComponent
            guard isPathSafe(key) else { continue }
            guard let data = FileManager.default.contents(atPath: file.path),
                  let value = JSONValue.parse(String(decoding: data, as: UTF8.self)),
                  isCurrentDocumentVersion(value["version"] ?? .null),
                  let recordValue = value["record"] else { continue }
            let record: ProjectionCacheRecord
            do {
                record = try ProjectionJSON.decode(ProjectionCacheRecord.self, from: recordValue)
                guard record.isValid() else { throw SessionError.invalidPayload("checkpoint record fails its schema") }
            } catch {
                backupAndSkip(key: key, file: file, error: error, warnings: &warnings)
                continue
            }
            records[key] = record
        }
    }

    /// 文档的版本戳是不是当前这一版(json 后端 format.ts:127 只做类型与成员判断):直接比数字,
    /// 不经整数转换——坏掉的文档里什么数都可能有,`1e19`、无穷这类转整数会让进程当场崩;
    /// 小数、NaN、别的版本一律不接受。
    private static func isCurrentDocumentVersion(_ stamped: JSONValue) -> Bool {
        if case .number(let number) = stamped { return number == Double(documentVersion) }
        return false
    }

    /// 把一份模式过不了的存量记录挪出可读集,字节留在盘上供查看;同名备份盖旧
    /// (per-record-unit.ts:273-286,rename 盖写,更新的字节才值得留)。挪不动就当它不存在,
    /// 警告照发。
    private static func backupAndSkip(key: SessionId, file: URL, error: Error, warnings: inout [String]) {
        let backup = file.path + ".bak.\(backupStamp())"
        if Darwin.rename(file.path, backup) != 0 {
            let code = errno
            warnings.append("session projection cache: invalid record for \"\(key)\" could not be moved aside (cache stays stale): errno \(code) (\(error))")
            return
        }
        warnings.append("session projection cache: invalid record for \"\(key)\" moved to \"\(backup)\" (cache stays stale): \(error)")
    }

    /// 本地时间 `yyyyMMddHHmm` 的备份后缀(per-record-unit.ts:342-346)。
    private static func backupStamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMddHHmm"
        return formatter.string(from: Date())
    }

    /// 一场会话的文档路径;键必须是路径安全的段(per-record-unit.ts:348-353)。
    private static func recordPath(directory: URL, id: SessionId) throws -> URL {
        guard isPathSafe(id) else {
            throw SessionError.invalidPayload("session projection cache: record key '\(id)' is not path-safe (must match [a-zA-Z0-9_-]+)")
        }
        return directory.appendingPathComponent("\(id).json")
    }

    /// 原子整份替换(storage-json/src/atomic.ts:18-34):同目录临时文件(0600)写全、fsync、
    /// `rename` 盖掉目标——同会话单写者,last-write-wins 是这里的本意——最后 fsync 父目录把
    /// 目录项也落定;失败清掉临时文件再抛。
    private static func writeAtomic(path: String, data: Data) throws {
        let directory = (path as NSString).deletingLastPathComponent
        let temporary = (directory as NSString).appendingPathComponent(".\(UUID().uuidString).tmp")
        func posixError(_ what: String) -> Error {
            let code = errno
            return NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                           userInfo: [NSLocalizedDescriptionKey: "session projection cache: \(what) failed (errno \(code))"])
        }
        let fd = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if fd < 0 { throw posixError("open temporary file") }
        defer { Darwin.close(fd) }
        // 改名成功之前的任何失败都清掉临时文件(atomic.ts:30-32),不留 `.tmp` 垃圾。
        var renamed = false
        defer { if !renamed { try? FileManager.default.removeItem(atPath: temporary) } }
        let written = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return Darwin.write(fd, base, buffer.count)
        }
        if written != data.count { throw posixError("write temporary file") }
        if Darwin.fsync(fd) != 0 { throw posixError("fsync temporary file") }
        if Darwin.rename(temporary, path) != 0 { throw posixError("rename over record document") }
        renamed = true
        let directoryFD = Darwin.open(directory, O_RDONLY)
        if directoryFD < 0 { throw posixError("open record directory") }
        defer { Darwin.close(directoryFD) }
        if Darwin.fsync(directoryFD) != 0 { throw posixError("fsync record directory") }
    }

    /// 文档序列化:人能读的整份净态,带缩进与尾随换行(format.ts:1-9、101-103)。
    private static func encodeDocument(_ document: ProjectionCacheDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(document)
        data.append(0x0A)
        return data
    }

    /// 键的路径安全集:每个 OS 上都安全的 ASCII 段(per-record-unit.ts:19 的 SAFE_KEY_RE)。
    private static func isPathSafe(_ key: String) -> Bool {
        !key.isEmpty && key.allSatisfy { character in
            (character.isASCII && (character.isLetter || character.isNumber)) || character == "_" || character == "-"
        }
    }

    // MARK: - 身份(DSH index.ts:319-391)

    /// 头单独能作证的身份字段(lifecycleIdentityOf,index.ts:319-327)。
    private static func lifecycleIdentityOf(_ header: SessionHeader) -> ProjectionCacheIdentity {
        ProjectionCacheIdentity(formatVersion: header.version, createdAt: header.createdAt,
                                cwd: header.cwd, isSeeded: header.isSeeded, inheritedEventCount: nil)
    }

    /// 完整的折叠身份:头加精确继承切点(identityOf,index.ts:329-339)。未分叉的会话切点必是 0。
    private func identityOf(_ header: SessionHeader, _ inheritedEventCount: SessionLogOffset) throws -> ProjectionCacheIdentity {
        if !header.isSeeded && inheritedEventCount.value != 0 {
            throw SessionError.invalidPayload("unseeded projection-cache identity inherited event count must be 0")
        }
        return ProjectionCacheIdentity(formatVersion: header.version, createdAt: header.createdAt,
                                       cwd: header.cwd, isSeeded: header.isSeeded,
                                       inheritedEventCount: inheritedEventCount.value)
    }

    /// 存量记录能否给调用方的折叠垫底:当前格式代、同一条生命周期、同一个继承切点
    /// (identityMatches,index.ts:350-353)。另一个切点折出的记录把切点编在单元状态里,
    /// 混进续折会一路带进下一份检查点;缺血统字段按未分叉解读:对未分叉调用方精确,对分叉
    /// 调用方过不去比对。
    private static func identityMatches(_ stored: ProjectionCacheIdentity, _ expected: ProjectionCacheIdentity) -> Bool {
        currentLifecycleMatches(stored, expected)
            && (stored.inheritedEventCount ?? 0) == (expected.inheritedEventCount ?? 0)
    }

    /// 存量记录是否是当前格式代里调用方那条生命周期折出来的(currentLifecycleMatches,
    /// index.ts:361-364)。缺格式代证明不了折叠语义,永不匹配;这是头单独能查的全部身份,
    /// 也是视图需要的全部身份。
    private static func currentLifecycleMatches(_ stored: ProjectionCacheIdentity, _ expected: ProjectionCacheIdentity) -> Bool {
        stored.formatVersion == expected.formatVersion && lifecycleIdentityMatches(stored, expected)
    }

    /// 区分一条生命周期与另一条的格式无关字段(lifecycleIdentityMatches,index.ts:383-391)。
    private static func lifecycleIdentityMatches(_ stored: ProjectionCacheIdentity, _ expected: ProjectionCacheIdentity) -> Bool {
        stored.createdAt == expected.createdAt
            && stored.cwd == expected.cwd
            && (stored.isSeeded ?? false) == (expected.isSeeded ?? false)
    }

    // MARK: - 行形状换算(登记处的检查点行 ↔ 文档行)

    private static func cacheRows(_ rows: ProjectionCheckpoint) -> [String: ProjectionCacheRow] {
        rows.mapValues { ProjectionCacheRow(ver: $0.ver, seq: $0.seq, val: $0.val) }
    }

    private static func checkpointRows(_ rows: [String: ProjectionCacheRow]) -> ProjectionCheckpoint {
        rows.mapValues { ProjectionCheckpointRow(ver: $0.ver, seq: $0.seq, val: $0.val) }
    }

    /// 警告交到口子上;没人听就包含。锁内只取口子,回调在锁外跑。
    private func warning(_ message: String) {
        let handler = lock.withLock { warningHandler }
        handler?(message)
    }
}
