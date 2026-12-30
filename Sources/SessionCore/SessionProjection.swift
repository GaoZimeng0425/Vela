import Foundation

// 投影:对应 DSH session/session-projection/src/index.ts(ProjectionDefinition:83-133、
// ProjectionHandle:51-73、ErasedDefinition:214-226、SessionProjectionRegistry:282-956)
// 与 types.ts(客户端视图类型表)。每个投影是一对纯函数:initialState(空日志的初态)加
// apply(上一状态加一条事件得下一状态);登记处经 SessionStore 的事件观察者对每条已提交
// 事件立刻折全部投影,晚注册的用 initialState 加整段日志从头折构建,冷读(没有活日志)
// 用同一对函数折文件尾并可用检查点行垫底。
// 与 DSH 的语言差异(决策约定,详见各处注释):
// - DSH 的「不关心的事件必须返回同一个引用,同引用等于零下游工作」(Object.is,index.ts:88-93)
//   在 Swift 值语义下是:不关心时原样返回传入的状态;登记处用 == 判断状态没变,没变就是零下游
//   工作——不发变更通知、不挪视图比较值。State: Equatable 就是为此。
// - DSH 的视图以 Object.is 比较原始结果、靠对象复用引用来抑制发布(index.ts:101-104 的注释);
//   这里改为比较视图编码出的 JSONValue,值相等即未变,不需要引用复用的技巧。
// - DSH 靠 Cordis 订阅 session/event、WeakMap 存每会话的格;这些是框架机制,不搬:这里经
//   SessionStore.addEventObserver 接上热驱动,格按会话 id 存,处置通知时清掉。登记处在会话
//   创建之前就有的,热驱动照常;登记晚了的,读路径懒构建补上,语义与 DSH 一致。
// 锁的规矩:登记处一把 NSRecursiveLock 保护全部内部状态;热驱动在日志观察者回调里跑(也就是
// 在日志锁内),所以 apply 与视图计算不得阻塞、不得做 I/O;读路径绝不持登记处锁去调日志的
// 方法——需要的会话事实先捕捉(SessionFacts)再拿锁,避免与热驱动互相等锁。监听回调在锁内
// 同步发出,回调里可以重入本登记处(递归锁),也可以读日志(调用线程多半已持日志锁)。
// DSH 里驱动或监听抛错会沿 session/event 上抛;Vela 的观察者合同是失败不改变 append 的返回值
// (事件已提交),所以热驱动的错误交到一个可设的报错口子上(`setDriveErrorHandler`),没设就包含;
// 出错的那一格留在原水位,下一个读路径或下一条事件会从同一份日志补折,读的人照常看到错误。
// restore / hydrate 的错误照常抛给调用方。

// MARK: - 定义契约

/// 一个领域的状态折算单元:一对纯同步函数加声明,可选带客户端视图——绝不是不透明的读取器
/// (DSH ProjectionDefinition,index.ts:75-125)。框架对每条已提交事件驱动 apply;领域自己
/// 不持任何订阅。全部函数必须同步(异步单元会撕裂读取的一致切口);State 必须是纯 JSON
/// (持久化投影缓存的前提)。
public protocol SessionProjectionDefinition: Sendable {
    /// 投影状态的类型:Sendable 值类型,可无损转 JSON。
    associatedtype State: Sendable, Codable, Equatable
    /// 这个单元拥有的投影键。
    static var key: String { get }
    /// 持久化缓存的失效版本。状态字段或折算语义变化时递增;只加可选字段且旧检查点后续重放
    /// 与全量重放一致的加法可以不增(index.ts:118-124)。
    static var stateVersion: Int { get }
    /// 空日志与其不可变会话元数据的初态(index.ts:80-86)。
    static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> State
    /// 纯转换:上一状态 + 一条已提交事件 → 下一状态。不关心的事件必须原样返回传入的状态:
    /// 登记处用 == 判断状态没变,没变就是零下游工作(Swift 值语义下 DSH `Object.is`
    /// 同引用规矩的对应物,index.ts:88-93)。
    func apply(_ state: State, event: SessionEvent) throws -> State
}

/// 客户端视图(DSH 的 wire,index.ts:96-117):主机内投影不实现它,不参与 snapshot;
/// 实现了它才进 snapshot 与摘要键集合。
public protocol SessionProjectionWiring: SessionProjectionDefinition {
    /// 线上视图值的类型:可无损转 JSON 的整值。
    associatedtype View: Sendable, Codable
    /// 会话摘要是否携带这个单元;声明 false 的键不进 summaryKeys(index.ts:109-116)。
    static var summary: Bool { get }
    /// 状态 → 线上视图(读侧投影)。实时的驱动只在视图的 JSON 与上一次不同时发布
    /// (DSH 用 Object.is 比较原始结果,这里是比较编码值,见文件头)。
    func view(_ state: State) -> View
}

extension SessionProjectionWiring {
    /// 缺省进摘要(DSH `wire.summary` 省略即 true,index.ts:110-111)。
    public static var summary: Bool { true }
}

// MARK: - 读侧值类型

/// 单键变更(change feed 的一行;DSH ProjectionChangeListener 的 value + key,index.ts:133-138)。
public struct ProjectionChange: Sendable, Equatable {
    /// 发生变更的投影键。
    public let key: String
    /// 变更后的客户端视图,已编码成 JSON。
    public let val: JSONValue

    public init(key: String, val: JSONValue) {
        self.key = key
        self.val = val
    }
}

/// 单键变更监听:某场会话某个单元的视图变了。`seq` 是发出时该单元的水位(引发变更的那条
/// 事件的 seq)。回调在登记处锁内同步跑,不得阻塞。
public typealias ProjectionChangeListener = @Sendable (SessionLog, String, JSONValue, SessionSeq) -> Void

/// 事件级变更监听:一条已提交事件让至少一个带视图的单元变了。`changes` 按登记顺序每单元
/// 一行;`seq` 是引发变更的事件 seq(DSH ProjectionEventChangeListener,index.ts:148-152)。
public typealias ProjectionEventChangeListener = @Sendable (SessionLog, [ProjectionChange], SessionSeq) -> Void

/// 一次一致读取的切口(DSH ProjectionSnapshot,index.ts:199-204)。`asOfSeq` 是共享水位:
/// 全部值都反映到这条事件为止;空日志是 -1(DSH SessionSeqCursor 的裸数字形状)。
public struct ProjectionSnapshot: Sendable, Equatable {
    public let asOfSeq: Int
    /// 每个被选中的带视图投影的整值。
    public let values: [String: JSONValue]

    public init(asOfSeq: Int, values: [String: JSONValue]) {
        self.asOfSeq = asOfSeq
        self.values = values
    }
}

/// 一个单元的检查点行:内部状态(纯 JSON)、折到的最后一条事件序号、产出的 stateVersion
/// (DSH CheckpointRow,projection-cache/spec.ts:21)。行绝不是权威,只是折算捷径:
/// restore 在版本不匹配或行水位越过日志尾时丢弃它。
public struct ProjectionCheckpointRow: Sendable, Equatable {
    /// 折出这份状态的单元的 stateVersion。
    public let ver: Int
    /// 折进 `val` 的最后一条事件的 seq;空日志是 -1。
    public let seq: Int
    /// 单元的内部状态,纯 JSON。
    public let val: JSONValue

    public init(ver: Int, seq: Int, val: JSONValue) {
        self.ver = ver
        self.seq = seq
        self.val = val
    }
}

/// 检查点行按投影键索引(一场会话的持久化缓存值;DSH ProjectionCheckpoint,session-data/data.ts:109)。
public typealias ProjectionCheckpoint = [String: ProjectionCheckpointRow]

/// 冷读的结果:供给日志尾的快照切口,加上该切口的刷新检查点行(可直接写回持久缓存)。
/// DSH 现在拆成两步、不返回这个形状:`decodeCheckpoint` 只解行(session-data/state.ts:303),
/// `restoreFromCheckpoint` 把行装进格再折到日志末尾(session-data/state.ts:329)。
public struct ProjectionRestoreResult: Sendable, Equatable {
    public let snapshot: ProjectionSnapshot
    public let checkpoint: ProjectionCheckpoint

    public init(snapshot: ProjectionSnapshot, checkpoint: ProjectionCheckpoint) {
        self.snapshot = snapshot
        self.checkpoint = checkpoint
    }
}

// MARK: - JSONValue 与 Codable 之间的转换

/// `Codable` 值与 `JSONValue` 之间的内部转换(检查点的 `val` 与全部视图都走这里)。
/// DSH 用 zod 的 stateSchema/viewSchema 在边界上校验 plain JSON;Swift 用 Codable 的编解码
/// 代替:解不开就是非法状态或非法视图。
enum ProjectionJSON {
    /// Encodable → JSONValue(经 JSON 数据中转,键名与形状原样)。
    static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// JSONValue → Decodable;解不开抛错(等价 DSH 的 `stateSchema.parse` / `viewSchema.parse`)。
    static func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(type, from: data)
    }
}

// MARK: - 类型擦除

/// 擦除后的视图盒(DSH 的 `ErasedDefinition.wire`,index.ts:216-225):登记处的机器只认这份,
/// 具体类型在登记时已经证明过。
private protocol AnyWiring: Sendable {
    /// 是否进会话摘要(DSH `wire.summary`;无视图投影没有这个概念,不进摘要键集合)。
    var summary: Bool { get }
    /// 状态 → 视图的 JSON。状态与登记的定义不匹配是内部不变式被破坏,抛错。
    func viewJSON(_ state: Any) throws -> JSONValue
}

private struct AnyWiringBox<D: SessionProjectionWiring>: AnyWiring {
    let base: D

    var summary: Bool { D.summary }

    func viewJSON(_ state: Any) throws -> JSONValue {
        guard let typed = state as? D.State else {
            throw SessionError.projectionMissing("session projection \"\(D.key)\" cell state does not match its registered definition")
        }
        return try ProjectionJSON.encode(base.view(typed))
    }
}

/// 擦除后的定义(DSH `ErasedDefinition`,index.ts:216-225):登记契约已证明过具体类型,
/// 机器只经这份工作。状态装在 Any 里,进出都由本盒做类型检查。
private protocol AnyDefinition: Sendable {
    var key: String { get }
    var stateVersion: Int { get }
    /// 摘要成员标记:有视图的投影是它的 `summary`;无视图投影是 nil(DSH 的 `wire?.summary`,
    /// 是 undefined,index.ts:412-414)——同 key 共享时要和 false 区分开。
    var summary: Bool? { get }
    var hasView: Bool { get }
    func initialState(_ header: SessionHeader, _ inheritedEventCount: SessionLogOffset) -> Any
    func apply(_ state: Any, _ event: SessionEvent) throws -> Any
    /// 状态没变的判断(DSH `Object.is` 的 Swift 对应物:值相等)。
    func isSame(_ a: Any, _ b: Any) -> Bool
    func encodeState(_ state: Any) throws -> JSONValue
    func decodeState(_ value: JSONValue) throws -> Any
    func viewJSON(_ state: Any) throws -> JSONValue
}

private struct AnyDefinitionBox<D: SessionProjectionDefinition>: AnyDefinition {
    let base: D
    /// D 同时遵循 SessionProjectionWiring 时才有;由 register 的重载在编译期选好。
    let wiring: AnyWiring?

    var key: String { D.key }
    var stateVersion: Int { D.stateVersion }
    var summary: Bool? { wiring?.summary }
    var hasView: Bool { wiring != nil }

    func initialState(_ header: SessionHeader, _ inheritedEventCount: SessionLogOffset) -> Any {
        D.initialState(header: header, inheritedEventCount: inheritedEventCount)
    }

    func apply(_ state: Any, _ event: SessionEvent) throws -> Any {
        guard let typed = state as? D.State else {
            throw SessionError.projectionMissing("session projection \"\(D.key)\" cell state does not match its registered definition")
        }
        return try base.apply(typed, event: event)
    }

    func isSame(_ a: Any, _ b: Any) -> Bool {
        guard let ta = a as? D.State, let tb = b as? D.State else { return false }
        return ta == tb
    }

    func encodeState(_ state: Any) throws -> JSONValue {
        guard let typed = state as? D.State else {
            throw SessionError.projectionMissing("session projection \"\(D.key)\" cell state does not match its registered definition")
        }
        return try ProjectionJSON.encode(typed)
    }

    func decodeState(_ value: JSONValue) throws -> Any {
        try ProjectionJSON.decode(D.State.self, from: value)
    }

    func viewJSON(_ state: Any) throws -> JSONValue {
        guard let wiring else {
            throw SessionError.projectionMissing("session projection \"\(D.key)\" has no wire view")
        }
        return try wiring.viewJSON(state)
    }
}

// MARK: - 登记处内部结构

/// 每会话每单元的水位格(DSH UnitCell,index.ts:231-237)。全部访问都在登记处锁内。
private struct UnitCell {
    /// 折到 observedSeq 为止的状态(具体类型已由定义证明,装在 Any 里)。
    var state: Any
    /// 最后一条过 apply 的事件 seq;空日志 -1(DSH observedSeq 是 SessionSeqCursor)。
    var observedSeq: Int
    /// 上一次已发布的视图的 JSON,作下次变更的比较基准;nil 表示没有可比较的上一次视图
    /// (DSH 的 `views: [previous, current]` 两槽缓冲收成这一个值:状态没变时不挪它,
    /// 无人监听期间的变更把它清空,下一次有人监听的变更必然发布——照 index.ts:676-691、
    /// 919-938 的行为)。
    var lastViewJSON: JSONValue?
}

/// 报错文本里摘要标记的写法:有视图写 true/false,无视图写 undefined(照 DSH 的 `wire?.summary`)。
private func summaryText(_ summary: Bool?) -> String {
    summary.map(String.init) ?? "undefined"
}

/// 一个共享单元与它的每会话格。同 key 的多次登记共享同一单元并计数;最后一次释放撤出实时
/// 驱动、restore 与客户端快照,检查点照读最后一格,留住的手柄读仍按原定义补折
/// (DSH Registration,index.ts:243-252)。全部访问都在登记处锁内。
private final class Registration: @unchecked Sendable {
    let definition: AnyDefinition
    private struct Entry {
        weak var session: SessionLog?
        var cell: UnitCell
    }

    /// 每场会话一格,按会话对象存(DSH 用 WeakMap 按对象存,session-data/state.ts:77):同 id 的两份独立日志
    /// (活着的、回放用的、临时构造的)各折各的,一份日志的状态不会折进另一份。
    private nonisolated(unsafe) var cells: [ObjectIdentifier: Entry] = [:]
    /// 活登记数;0 表示已释放的前身。
    nonisolated(unsafe) var refs: Int = 1

    init(definition: AnyDefinition) {
        self.definition = definition
    }

    /// 一场会话的格;没有、或这个地址已经被别的新对象复用(旧会话早已释放),都算没有。
    func cell(for session: SessionLog) -> UnitCell? {
        guard let entry = cells[ObjectIdentifier(session)], entry.session === session else { return nil }
        return entry.cell
    }

    func setCell(_ cell: UnitCell, for session: SessionLog) {
        cells[ObjectIdentifier(session)] = Entry(session: session, cell: cell)
    }

    /// 去掉会话对象已经释放的格。
    func sweepReleased() {
        cells = cells.filter { $0.value.session != nil }
    }
}

/// 一次读需要的会话事实:在拿登记处锁之前捕捉。热驱动的调用线程已持日志锁(观察者回调),
/// 重入读不阻塞;独立读路径先读日志再拿锁——绝不持登记处锁去调日志的方法,避免与热驱动
/// 互相等锁。
private struct SessionFacts {
    /// 被读的日志本身;格按它存,不按 id。
    let session: SessionLog
    /// 捕捉时刻的日志长度(= 下一条事件的 seq)。
    let seq: Int
    /// 捕捉时刻的完整事件快照;事件 seq == 下标(连续性契约)。
    let events: [SessionEvent]
    let header: SessionHeader
    let inheritedEventCount: SessionLogOffset

    init(_ session: SessionLog) {
        self.session = session
        seq = session.seq.value
        events = session.snapshotEvents()
        header = session.header
        inheritedEventCount = session.inheritedEventCount
    }

    /// 前缀 [0, upTo) 的事件,给 buildCell 用。
    func events(upTo: Int) -> [SessionEvent] {
        Array(events[0..<min(upTo, events.count)])
    }
}

// MARK: - 登记处

/// 投影单元表与其驱动(DSH SessionProjectionRegistry,index.ts:294-712):一个实例对应一个
/// SessionStore,构造时接上该 store 的每场会话。每条已提交事件立刻过全部活单元的 apply
/// (热驱动);状态变了才算视图,视图变了才发变更通知。格懒构建:登记晚于事件流的单元、
/// 或比登记处更老的会话,第一次触碰(事件或读)时用 initialState 加整段日志从头折。
public final class SessionProjectionRegistry: Sendable {
    /// 登记手柄的读取与注销也走这把锁(同文件可达,故 fileprivate)。
    fileprivate let lock = NSRecursiveLock()
    /// 键 → 单元;DSH 的 Map 保插入序,这里另存一份键序驱动遍历与通知顺序。
    private nonisolated(unsafe) var registrations: [String: Registration] = [:]
    private nonisolated(unsafe) var registrationOrder: [String] = []
    /// 稳定的摘要键集合;键表一变就作废(index.ts:299)。
    private nonisolated(unsafe) var summaryKeySet: Set<String>?
    private nonisolated(unsafe) var listeners: [(id: UInt64, handler: ProjectionChangeListener)] = []
    private nonisolated(unsafe) var eventListeners: [(id: UInt64, handler: ProjectionEventChangeListener)] = []
    private nonisolated(unsafe) var nextListenerID: UInt64 = 0
    /// 热驱动出错时的去处;nil 表示只包含。
    private nonisolated(unsafe) var driveErrorHandler: (@Sendable (SessionLog, SessionEvent, Error) -> Void)?

    /// 建登记处并接到一个 store 上:每场会话经 store 的事件观察者接上热驱动。登记处建得比某些会话
    /// 晚时,store 的观察者会把已经活着的会话也接上;万一没接上,读路径的懒构建补齐——语义与 DSH 一致。
    public init(store: SessionStore) {
        _ = store.addEventObserver { [weak self] session, event in
            guard let self else { return }
            do {
                try self.drive(session, event)
            } catch {
                // 热驱动的错误接到报错口子上(见文件头注释):事件已提交,Vela 的观察者合同不允许它
                // 改变 append 的返回值;没设口子就只包含。出错的那一格留在原水位,下一条事件到来时
                // 先补折(同一个 apply,确定性的错会再抛一次到这里),读路径也会补折并如实抛给读的人。
                self.currentDriveErrorHandler?(session, event, error)
            }
        }
        // 清掉会话对象已经释放的格(DSH 用 WeakMap 随对象回收;这里靠处置通知顺手扫一遍)。
        _ = store.addDisposalHandler { [weak self] _ in
            guard let self else { return }
            self.sweepReleasedCells()
        }
    }

    /// 设热驱动报错的去处;nil 表示只包含。apply 或视图计算抛错时同步调用——多半在日志的锁内,
    /// 不得阻塞、不得再追加。
    public func setDriveErrorHandler(_ handler: (@Sendable (SessionLog, SessionEvent, Error) -> Void)?) {
        lock.withLock { driveErrorHandler = handler }
    }

    private var currentDriveErrorHandler: (@Sendable (SessionLog, SessionEvent, Error) -> Void)? {
        lock.withLock { driveErrorHandler }
    }

    // MARK: 登记

    /// 登记一个只在主机内的投影:状态不进客户端快照,检查点照折照存
    /// (DSH register 的 host-only 重载,index.ts:349-351)。
    /// - Returns: 可留住的读手柄;注销撤一次引用,留住的手柄注销后仍可读。
    @discardableResult
    public func register<D: SessionProjectionDefinition>(_ definition: D) throws -> SessionProjectionHandle<D> {
        try registerErased(definition, wiring: nil)
    }

    /// 登记一个带客户端视图的投影:参与 snapshot、摘要键集合与变更通知
    /// (DSH register 的 wire 重载,index.ts:337-341)。
    @discardableResult
    public func register<D: SessionProjectionWiring>(_ definition: D) throws -> SessionProjectionHandle<D> {
        try registerErased(definition, wiring: AnyWiringBox(base: definition))
    }

    private func registerErased<D: SessionProjectionDefinition>(_ definition: D, wiring: AnyWiring?) throws -> SessionProjectionHandle<D> {
        // stateVersion 必须是非负整数;Swift Int 恒为安全整数,只剩非负一条(index.ts:417-419)。
        guard D.stateVersion >= 0 else {
            throw SessionError.invalidPayload("session projection \"\(D.key)\" stateVersion must be a non-negative integer, got \(D.stateVersion)")
        }
        let box = AnyDefinitionBox(base: definition, wiring: wiring)
        return try lock.withLock {
            let key = D.key
            if let existing = registrations[key], existing.refs > 0 {
                // 同 key 共享:stateVersion 与 summary 必须一致,否则拒(index.ts:421-427)。
                if existing.definition.stateVersion != box.stateVersion {
                    throw SessionError.invalidPayload("session projection key \"\(key)\" is already registered at stateVersion \(existing.definition.stateVersion); refusing to share it with stateVersion \(box.stateVersion)")
                }
                // 无视图是 undefined,和 false 不是一回事(index.ts:425-426):无视图的单元不与
                // 「有视图但不进摘要」的单元共享同一个 key。
                if existing.definition.summary != box.summary {
                    throw SessionError.invalidPayload("session projection key \"\(key)\" is already registered with summary=\(summaryText(existing.definition.summary)); refusing to share it with summary=\(summaryText(box.summary))")
                }
                existing.refs += 1
            } else {
                // 新单元,或已释放前身的替换;键位沿用,不重排遍历序(index.ts:431-434)。
                registrations[key] = Registration(definition: box)
                if !registrationOrder.contains(key) {
                    registrationOrder.append(key)
                }
                summaryKeySet = nil
            }
            guard let registration = registrations[key] else {
                fatalError("session projection registration vanished under its own lock")
            }
            return SessionProjectionHandle(registration: registration, registry: self)
        }
    }

    // MARK: 读

    /// 读一个当前登记单元的状态,先把全部活单元补到会话当前水位;无关单元的视图不算
    /// (DSH stateOf,index.ts:473-482)。键未登记(或已释放)返回 nil。返回的是状态的
    /// JSON——登记处级擦除读的形状;要具体类型走 `SessionProjectionHandle.stateOf`。
    public func state(of session: SessionLog, key: String) throws -> JSONValue? {
        let facts = SessionFacts(session)
        return try lock.withLock {
            guard let registration = registrations[key], registration.refs > 0 else { return nil }
            try materializeCells(facts)
            guard let cell = registration.cell(for: facts.session) else { return nil }
            return try registration.definition.encodeState(cell.state)
        }
    }

    /// 每个带视图的活单元的一次一致切口;只算被选中的单元——没选的、无视图的既不折也不推进
    /// (DSH getProjections,index.ts:540-558)。`keys` 省略算全部带视图单元;键未登记的省略。
    public func snapshot(_ session: SessionLog, keys: Set<String>? = nil) throws -> ProjectionSnapshot {
        let facts = SessionFacts(session)
        return try lock.withLock {
            var values: [String: JSONValue] = [:]
            for key in registrationOrder {
                guard let registration = registrations[key], registration.refs > 0 else { continue }
                guard registration.definition.hasView else { continue }
                if let keys, !keys.contains(registration.definition.key) { continue }
                let cell = try Self.cellFor(registration, facts: facts)
                values[registration.definition.key] = try registration.definition.viewJSON(cell.state)
            }
            return ProjectionSnapshot(asOfSeq: Self.cursorBefore(facts.seq), values: values)
        }
    }

    /// 会话摘要携带的键:每个带视图且未声明 `summary: false` 的活单元。集合在键表变化前
    /// 稳定;把它传给 snapshot / viewCheckpoint 的 keys 用(DSH summaryKeys,index.ts:594-608)。
    public func summaryKeys() -> Set<String> {
        lock.withLock {
            if let cached = summaryKeySet { return cached }
            var keys = Set<String>()
            for key in registrationOrder {
                guard let registration = registrations[key], registration.refs > 0 else { continue }
                if registration.definition.hasView && registration.definition.summary == true {
                    keys.insert(registration.definition.key)
                }
            }
            summaryKeySet = keys
            return keys
        }
    }

    // MARK: 变更订阅

    /// 订阅单键变更:每个带视图单元的视图变化各通知一次,随后是事件级监听
    /// (DSH onChanged,index.ts:495-503)。回调在登记处锁内同步跑。
    public func onChanged(_ listener: @escaping ProjectionChangeListener) -> SessionStoreRegistration {
        lock.withLock {
            let id = nextListenerID
            nextListenerID += 1
            listeners.append((id, listener))
            return SessionStoreRegistration { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.listeners.removeAll { $0.id == id } }
            }
        }
    }

    /// 订阅事件级变更:每条让至少一个带视图单元变化的事件通知一次,在该事件全部单元驱动完、
    /// 全部单键监听发完之后;单元或单键监听抛错时,抛错前收集到的变更照发
    /// (DSH onEventChanged,index.ts:516-524)。
    public func onEventChanged(_ listener: @escaping ProjectionEventChangeListener) -> SessionStoreRegistration {
        lock.withLock {
            let id = nextListenerID
            nextListenerID += 1
            eventListeners.append((id, listener))
            return SessionStoreRegistration { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.eventListeners.removeAll { $0.id == id } }
            }
        }
    }

    // MARK: 检查点与冷读

    /// 一场会话全部单元的状态级检查点,格缺就懒构建(DSH checkpoint,session-data/state.ts:266-302)。
    /// `val` 是状态的 JSON——Swift 值类型天然 detached,不存在 DSH 防的活引用外漏。
    /// 已释放的单元出这场会话的最后一格,没有格就不出行。
    public func checkpoint(_ session: SessionLog) throws -> ProjectionCheckpoint {
        let facts = SessionFacts(session)
        return try lock.withLock {
            var rows: ProjectionCheckpoint = [:]
            for key in registrationOrder {
                guard let registration = registrations[key] else { continue }
                let cell: UnitCell
                if registration.refs > 0 {
                    cell = try Self.cellFor(registration, facts: facts)
                } else if let existing = registration.cell(for: facts.session) {
                    cell = existing
                } else {
                    continue
                }
                rows[registration.definition.key] = ProjectionCheckpointRow(
                    ver: registration.definition.stateVersion,
                    seq: cell.observedSeq,
                    val: try registration.definition.encodeState(cell.state),
                )
            }
            return rows
        }
    }

    /// restore 的尾读该从 stored log 的哪条开始:比全部活单元的最低可用水位低一条。
    /// 行可用指 `ver` 与活单元的 stateVersion 一致;缺行或版本不匹配把该键的起点拉回 0,
    /// 整段重折(DSH 原先的 restoreFloor;12-07 拆进状态登记处后没有这个名字,越过日志尾的行直接跳过,
    /// session-data/state.ts:320-323)。低一条是承重设计:尾读由此能证明
    /// stored log 还伸到哪,restore 才能识破缩水到行水位之下的日志。没有活单元时 nil。
    public func restoreFloor(_ checkpoint: ProjectionCheckpoint) -> SessionLogOffset? {
        lock.withLock {
            var floor: Int?
            for key in registrationOrder {
                guard let registration = registrations[key], registration.refs > 0 else { continue }
                let row = checkpoint[registration.definition.key]
                let need = row != nil && row?.ver == registration.definition.stateVersion
                    ? max(row!.seq + 1, 0)
                    : 0
                floor = floor.map { min($0, need) } ?? need
            }
            return floor.map { SessionLogOffset(unvalidated: max($0 - 1, 0)) }
        }
    }

    /// 零日志读的视图梯级:检查点里 `ver` 匹配的行,状态解开后直接出视图;版本不匹配、解不开
    /// 或缺行的键缺席——调用方当作「暂无可用值」,要新的走完整读路径
    /// (DSH getProjectionsFromCache,index.ts:628-647)。
    public func viewCheckpoint(_ checkpoint: ProjectionCheckpoint, keys: Set<String>? = nil) throws -> [String: JSONValue] {
        try lock.withLock {
            var values: [String: JSONValue] = [:]
            for key in registrationOrder {
                guard let registration = registrations[key], registration.refs > 0 else { continue }
                let definition = registration.definition
                guard definition.hasView else { continue }
                if let keys, !keys.contains(definition.key) { continue }
                guard let row = checkpoint[definition.key], row.ver == definition.stateVersion else { continue }
                guard let state = try? definition.decodeState(row.val) else { continue }
                values[definition.key] = try definition.viewJSON(state)
            }
            return values
        }
    }

    /// 冷读:每个活单元折一段 stored log 尾,行可用就从行水位之后接着折——没有活日志也能折,
    /// 用与热驱动同一对函数(DSH restore,session-data/state.ts:381)。行可用当且仅当 `ver` 与活单元的
    /// stateVersion 一致、不早于 `baseSeq`(`seq >= baseSeq - 1`)且不越过供给的日志尾
    /// (`seq <= endSeq`);不可用的行丢弃、该键从 initialState 重折——这只对整段日志成立,
    /// 所以 `baseSeq > 0` 时行不可用直接抛错(调用方从 seq 0 重读,例如崩溃修复截短了日志)。
    /// 事件不连续同样抛错。返回供给日志尾的快照与刷新出的检查点行(只含活单元)。
    public func restore(_ checkpoint: ProjectionCheckpoint,
                        events: [SessionEvent],
                        baseSeq: SessionLogOffset,
                        header: SessionHeader,
                        inheritedEventCount: SessionLogOffset) throws -> ProjectionRestoreResult {
        try lock.withLock {
            let output = try restoreLocked(checkpoint, events: events, baseSeq: baseSeq,
                                           header: header, inheritedEventCount: inheritedEventCount)
            var rows: ProjectionCheckpoint = [:]
            for row in output.refreshed {
                guard let registration = registrations[row.key] else { continue }
                rows[row.key] = ProjectionCheckpointRow(
                    ver: row.ver,
                    seq: row.seq,
                    val: try registration.definition.encodeState(row.state),
                )
            }
            return ProjectionRestoreResult(snapshot: output.snapshot, checkpoint: rows)
        }
    }

    /// 恢复一个精确切口并把状态装到备好的会话上;之后的发布复用这些格,普通的活读与事件驱动
    /// 只把构造期自带的尾段精确推进一次(DSH restoreFromCheckpoint,session-data/state.ts:303-329)。全部活单元已在
    /// 供给切口的水位上就直接出视图,不重折。
    public func hydrate(_ session: SessionLog,
                        checkpoint: ProjectionCheckpoint,
                        events: [SessionEvent],
                        baseSeq: SessionLogOffset) throws -> ProjectionSnapshot {
        // header 与 inheritedEventCount 是不可变属性,读它们不需要日志的锁。
        try lock.withLock {
            let endSeq = events.last?.seq.value ?? Self.cursorBefore(baseSeq.value)
            var complete = true
            for key in registrationOrder {
                guard let registration = registrations[key], registration.refs > 0 else { continue }
                if registration.cell(for: session)?.observedSeq != endSeq {
                    complete = false
                    break
                }
            }
            if complete {
                var values: [String: JSONValue] = [:]
                for key in registrationOrder {
                    guard let registration = registrations[key], registration.refs > 0 else { continue }
                    guard registration.definition.hasView else { continue }
                    guard let cell = registration.cell(for: session) else { continue }
                    values[registration.definition.key] = try registration.definition.viewJSON(cell.state)
                }
                return ProjectionSnapshot(asOfSeq: endSeq, values: values)
            }
            let restored = try restoreLocked(checkpoint, events: events, baseSeq: baseSeq,
                                             header: session.header, inheritedEventCount: session.inheritedEventCount)
            for row in restored.refreshed {
                guard let registration = registrations[row.key], registration.refs > 0 else { continue }
                if let current = registration.cell(for: session), current.observedSeq > row.seq { continue }
                registration.setCell(UnitCell(state: row.state, observedSeq: row.seq, lastViewJSON: nil), for: session)
            }
            return restored.snapshot
        }
    }

    // MARK: 驱动(模块内)

    /// 热驱动(DSH drive,index.ts:657-703):一条已提交事件过全部活单元;状态变的单元算视图,
    /// 视图变的先逐键发通知,最后发一次事件级通知。apply 或单键监听抛错时,抛错前收集到的
    /// 变更照发给事件级监听,错误向上抛。
    func drive(_ session: SessionLog, _ event: SessionEvent) throws {
        var changes: [ProjectionChange] = []
        var facts: SessionFacts?
        do {
            while true {
                var needFacts = false
                try lock.withLock {
                    needFacts = try !driveOnce(session, event, facts: facts, changes: &changes)
                }
                if !needFacts { break }
                // 有单元缺历史(缺格或落后):出锁捕捉会话事实再重进。调用线程多半已持日志锁
                // (观察者回调),捕捉是重入读;独立调用路径也只是短暂读,不持登记处锁。
                facts = SessionFacts(session)
            }
        } catch {
            notifyEventListeners(session, seq: event.seq, changes: changes)
            throw error
        }
        notifyEventListeners(session, seq: event.seq, changes: changes)
    }

    /// 驱动一遍;返回 false 表示有单元缺历史而 `facts` 还没捕捉,调用方补捕捉后重试。
    private func driveOnce(_ session: SessionLog, _ event: SessionEvent, facts: SessionFacts?, changes: inout [ProjectionChange]) throws -> Bool {
        let eventSeq = event.seq.value
        let live = liveRegistrationsLocked()
        if facts == nil {
            for (_, registration) in live {
                guard let cell = registration.cell(for: session), cell.observedSeq >= eventSeq - 1 else {
                    return false
                }
            }
        }
        // 有人听才算视图(DSH `observed`,index.ts:658)。
        let observed = !listeners.isEmpty || !eventListeners.isEmpty
        for (_, registration) in live {
            let definition = registration.definition
            // 这条事件已折过(并发读路径推进过)→ 整个单元跳过(session-data/state.ts:246-250)。
            if let cell = registration.cell(for: session), cell.observedSeq >= eventSeq { continue }
            var cell = registration.cell(for: session)
            if cell == nil {
                // 流中途的晚构建:本事件之前的历史从头折(seq 即日志下标,前缀切片精确),
                // 再走正常路径吃这条事件(session-data/state.ts:224)。
                cell = try Self.buildCell(definition, session.header, session.inheritedEventCount,
                                          facts.map { $0.events(upTo: eventSeq) } ?? [])
            } else if var existing = cell, existing.observedSeq < eventSeq - 1, let facts {
                // 落后的格先静默补折到位(session-data/state.ts:236)。
                try Self.advanceCell(definition, &existing, facts: facts, throughSeq: eventSeq - 1)
                cell = existing
            }
            guard var cellNow = cell else { continue }
            let previousState = cellNow.state
            let next = try definition.apply(previousState, event)
            // 状态没变 == 零下游工作(DSH Object.is;这里按决策约定用 ==)。
            let changed = !definition.isSame(next, previousState)
            cellNow.state = next
            cellNow.observedSeq = eventSeq
            if changed && definition.hasView {
                // 挪比较值;有人听才算新视图并逐键通知(index.ts:675-692)。
                let previous = cellNow.lastViewJSON
                if observed {
                    let current = try definition.viewJSON(next)
                    cellNow.lastViewJSON = current
                    if previous != current {
                        let change = ProjectionChange(key: definition.key, val: current)
                        changes.append(change)
                        for (_, listener) in listeners {
                            listener(session, definition.key, current, event.seq)
                        }
                    }
                } else {
                    // 无人听期间的变更清掉比较值:下一次有人监听的变更必然发布(index.ts:689-690)。
                    cellNow.lastViewJSON = nil
                }
            }
            // 状态没变:上一次视图仍是下一次状态变化的合法比较值(index.ts:693-694)。
            registration.setCell(cellNow, for: session)
        }
        return true
    }

    /// 事件级通知在全部单元驱动完、全部单键通知发完之后发一次;抛错路径也照发已收集的变更
    /// (DSH finally,index.ts:696-702)。
    private func notifyEventListeners(_ session: SessionLog, seq: SessionSeq, changes: [ProjectionChange]) {
        guard !changes.isEmpty else { return }
        // 名单在锁内取快照再出锁逐个调:本方法在锁外跑,监听的登记与注销却在别的线程上改同一份名单。
        let handlers = lock.withLock { eventListeners.map(\.handler) }
        for listener in handlers {
            listener(session, changes, seq)
        }
    }

    // MARK: 格的构建与推进(锁内)

    /// 从 initialState 折整段事件前缀,产出水位停在最后一个折过事件的格
    /// (DSH buildCell,session-data/state.ts:377)。不碰登记处自身状态,做成静态给手柄共用。
    fileprivate static func buildCell(_ definition: AnyDefinition,
                                      _ header: SessionHeader,
                                      _ inheritedEventCount: SessionLogOffset,
                                      _ events: [SessionEvent]) throws -> UnitCell {
        var state = definition.initialState(header, inheritedEventCount)
        for event in events {
            state = try definition.apply(state, event)
        }
        return UnitCell(state: state, observedSeq: events.last?.seq.value ?? -1, lastViewJSON: nil)
    }

    /// 读(或懒构建)一个单元的格;已有的格静默补折到当前水位
    /// (DSH cellFor,session-data/state.ts:224)。调用方必须已捕捉 facts。
    fileprivate static func cellFor(_ registration: Registration, facts: SessionFacts) throws -> UnitCell {
        if var cell = registration.cell(for: facts.session) {
            try advanceCell(registration.definition, &cell, facts: facts, throughSeq: facts.seq - 1)
            registration.setCell(cell, for: facts.session)
            return cell
        }
        let cell = try buildCell(registration.definition, facts.header, facts.inheritedEventCount, facts.events)
        registration.setCell(cell, for: facts.session)
        return cell
    }

    /// 把一个已有的格沿连续前缀推进(DSH advanceCell,session-data/state.ts:415)。静默推进不发通知;
    /// 状态变化时作废视图比较值,下一次有人监听的状态变化必然发布。
    fileprivate static func advanceCell(_ definition: AnyDefinition,
                                        _ cell: inout UnitCell,
                                        facts: SessionFacts,
                                        throughSeq: Int) throws {
        if cell.observedSeq >= throughSeq { return }
        var seq = cell.observedSeq + 1
        while seq <= throughSeq {
            guard seq < facts.events.count, facts.events[seq].seq.value == seq else {
                // 提交日志的 seq 连续,走到这里说明事实快照与水位不一致。
                throw SessionError.invalidPayload("session projection \"\(definition.key)\" cannot advance across missing seq \(seq)")
            }
            let event = facts.events[seq]
            let next = try definition.apply(cell.state, event)
            if !definition.isSame(next, cell.state) {
                cell.lastViewJSON = nil
            }
            cell.state = next
            cell.observedSeq = seq
            seq += 1
        }
    }

    /// 把全部活单元的格补到会话当前水位(DSH 已没有 materializeCells:格在读的时候推进,
    /// session-data/state.ts:218-257;只在会话新建、日志还空时逐个取一次,index.ts:311-319)。
    private func materializeCells(_ facts: SessionFacts) throws {
        for key in registrationOrder {
            guard let registration = registrations[key], registration.refs > 0 else { continue }
            _ = try Self.cellFor(registration, facts: facts)
        }
    }

    /// 冷读的锁内实现:行的可用性判定、行水位之后的续折、不可用行从初态重折。
    /// 刷新行带具体状态,公开出口再编码成 JSON。
    private func restoreLocked(_ checkpoint: ProjectionCheckpoint,
                               events: [SessionEvent],
                               baseSeq: SessionLogOffset,
                               header: SessionHeader,
                               inheritedEventCount: SessionLogOffset) throws
        -> (snapshot: ProjectionSnapshot, refreshed: [(key: String, ver: Int, seq: Int, state: Any)]) {
        let endSeq = events.last?.seq.value ?? Self.cursorBefore(baseSeq.value)
        let beforeBase = Self.cursorBefore(baseSeq.value)
        var values: [String: JSONValue] = [:]
        var refreshed: [(key: String, ver: Int, seq: Int, state: Any)] = []
        for key in registrationOrder {
            guard let registration = registrations[key], registration.refs > 0 else { continue }
            let definition = registration.definition
            let row = checkpoint[key]
            let usable = row != nil
                && row!.ver == definition.stateVersion
                && row!.seq >= beforeBase
                && row!.seq <= endSeq
            if !usable && baseSeq.value > 0 {
                throw SessionError.invalidPayload("session projection \"\(definition.key)\" cannot restore from seq \(baseSeq.value): its checkpoint row is missing, version-mismatched, or beyond the supplied log end; re-read from seq 0")
            }
            // 行解不开等价 DSH stateSchema.parse 抛错,原样向上抛。
            var state = try usable ? definition.decodeState(row!.val) : definition.initialState(header, inheritedEventCount)
            let from = usable ? row!.seq : beforeBase
            var index = from - baseSeq.value + 1
            while index < events.count {
                let expected = baseSeq.value + index
                guard events[index].seq.value == expected else {
                    throw SessionError.invalidPayload("session projection \"\(definition.key)\" cannot restore across missing seq \(expected)")
                }
                state = try definition.apply(state, events[index])
                index += 1
            }
            if definition.hasView {
                values[definition.key] = try definition.viewJSON(state)
            }
            refreshed.append((key: definition.key, ver: definition.stateVersion, seq: endSeq, state: state))
        }
        return (snapshot: ProjectionSnapshot(asOfSeq: endSeq, values: values), refreshed: refreshed)
    }

    // MARK: 杂项

    /// 偏移量转它之前的那条游标:0 → -1,其余 seq-1(DSH cursorBefore,index.ts:268-270)。
    private static func cursorBefore(_ offset: Int) -> Int {
        offset == 0 ? -1 : offset - 1
    }

    /// 活单元列表,按登记顺序。
    private func liveRegistrationsLocked() -> [(key: String, registration: Registration)] {
        registrationOrder.compactMap { key in
            guard let registration = registrations[key], registration.refs > 0 else { return nil }
            return (key, registration)
        }
    }

    /// 键表变化后作废摘要键集合(手柄释放到最后一次引用的路径也走这里)。
    fileprivate func invalidateSummaryKeys() {
        lock.withLock { summaryKeySet = nil }
    }

    /// 清掉会话对象已经释放的格(对应 DSH 的 WeakMap 随对象回收,session-data/state.ts:77)。会话从 store 里移除
    /// 的时候**不**清它的格:处置通知里排在前面的清掉,排在后面的缓存就拿不到活格做最后一次检查点
    /// (DSH 里格随对象回收,没有这个先后问题)。处置只是顺手扫一遍;地址被新对象复用的情况由
    /// `Registration.cell(for:)` 的身份核对挡住。
    private func sweepReleasedCells() {
        lock.withLock {
            for registration in registrations.values {
                registration.sweepReleased()
            }
        }
    }
}

// MARK: - 登记手柄

/// 一次登记的注销凭据。手柄是值类型,拷贝出来的每一份共用同一个凭据:`release` 只有第一次生效
/// (DSH 的手柄是单个对象,dispose 恰一次,index.ts:452-455)。
private final class RegistrationLease: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func release(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if released { return }
        released = true
        body()
    }
}

/// 一个登记的手柄:注销独立于读取,注销后仍可按原定义折新事件读状态
/// (DSH ProjectionHandle,index.ts:40-65)。值类型,持登记单元、登记处与注销凭据的引用。
public struct SessionProjectionHandle<D: SessionProjectionDefinition>: Sendable {
    private let registration: Registration
    private let registry: SessionProjectionRegistry
    private let lease = RegistrationLease()

    fileprivate init(registration: Registration, registry: SessionProjectionRegistry) {
        self.registration = registration
        self.registry = registry
    }

    /// 读当前状态,含注销之后:按本手柄的原始定义折会话的已提交事件到当前水位。
    /// 返回的是值的拷贝,不要当成活引用去改(index.ts:42-52)。
    public func stateOf(_ session: SessionLog) throws -> D.State {
        let facts = SessionFacts(session)
        return try registry.lock.withLock {
            let cell = try SessionProjectionRegistry.cellFor(registration, facts: facts)
            guard let typed = cell.state as? D.State else {
                throw SessionError.projectionMissing("session projection \"\(D.key)\" cell state does not match its registered definition")
            }
            return typed
        }
    }

    /// 为一场会话造一个同步读器:不读状态、不做准备,调用时才有同 stateOf 的状态与失败
    /// (index.ts:54-59)。
    public func readerFor(_ session: SessionLog) -> @Sendable () throws -> D.State {
        { try self.stateOf(session) }
    }

    /// 撤一次登记引用;最后一次释放撤出实时驱动、restore 与客户端快照,检查点照读最后一格,
    /// 本手柄的读取仍可用(index.ts:61-64)。手柄的拷贝共用这一次:多调不重复撤。
    public func cancel() {
        lease.release {
            registry.lock.withLock {
                if registration.refs > 0 {
                    registration.refs -= 1
                    if registration.refs == 0 {
                        // 键表变了,摘要键集合作废(index.ts:443-445)。
                        registry.invalidateSummaryKeys()
                    }
                }
            }
        }
    }
}
