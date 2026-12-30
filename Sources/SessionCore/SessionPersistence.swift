import Foundation

// 持久化契约与错误:对应 DSH session-persistence/src/{index,handle,errors,revision,storage-contract}.ts
// (ADR-0033 第 3 步)。一条只追加的事件日志是运行时唯一的事实,持久化 seam 把它变成可重启的:
// `create`/`open` 返回逐会话的 `SessionHandle`,`read`/`append`/`flush`/`close` 承载全部日志访问
// 与单写者所有权;`stat`/`list` 只读会话头,不读正文、不取所有权。
// 共享的存储语义(index.ts:209-228):事件从 seq 0 连续、永不重写;撕裂的物理尾巴绝不进读结果,
// 写路径在第一次新追加之前把它截掉;读只接纳当前格式的记录,目录之外的类型 fail-closed 拒绝;
// `append` 尽力而为,只有应答的 `flush` 才承诺崩溃后还在。
// 错误分类照 errors.ts 收成一个枚举,消息文本逐字;DSH 的 AbortSignal 不搬(Swift 取消走任务
// 取消,句柄的 close 刻意不检查取消);`SessionHandleReadResult.eventState` 不搬——Swift 的事件
// 是值类型,读回的切片天然独占,不再有别名状态。

// MARK: - 访问与快照

/// 一次 open 给的日志访问(handle.ts:9-14):`write` 是读写——会话唯一的改写者,也读自己的日志;
/// `read` 只观察,不取所有权,与另一持有者(或另一进程)的写并存。
public enum SessionAccess: String, Sendable {
    case read
    case write
}

/// 后端自有的不透明修订令牌(revision.ts):同时标识一份存储来源与一版持久化日志。
/// 相等可视为日志未变;不相等不作任何承诺;写所有权变动不改变它。
/// 可比范围对同一个会话 id 而言:从文件身份派生的令牌跨实例、跨重启可比,只在内存里的(还没落盘的)
/// 只在同一实例内可比(DSH index.ts:345-353 说的是有 `persistenceId` 的后端,Vela 没有这一层)。
public struct SessionPersistenceRevision: Sendable, Equatable, Hashable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

/// 后端解析出的逐会话本地产物路径(errors.ts:79-90):给观察快照与拒绝诊断用,不授权读;
/// 日志访问仍走句柄的 `read`。它不是持久化的会话内容。
public struct SessionLocation: Sendable, Equatable {
    /// 后端自有的产物种类,例如 `jsonl`。
    public let kind: String
    /// 这场会话的后端产物的绝对路径。
    public let path: String

    public init(kind: String, path: String) {
        self.kind = kind
        self.path = path
    }
}

/// `stat`/`list` 返回的轻量观察(index.ts:50-71):只读会话头,不读事件正文。
public struct SessionPersistenceSnapshot: Sendable, Equatable {
    /// 一场已存储会话的独立元数据。
    public let header: SessionHeader
    /// 由文件元数据派生的尽力而为变更令牌(persistence.zh.md:357-361)。
    public let revision: SessionPersistenceRevision
    /// 物理产物的字节大小;后端能廉价给出才有(JSONL 给)。
    public let sizeBytes: Int?
    /// 产物位置;没有逐会话物化文件的场合缺省(未实体化的 pending 会话)。
    public let location: SessionLocation?

    public init(header: SessionHeader, revision: SessionPersistenceRevision, sizeBytes: Int? = nil, location: SessionLocation? = nil) {
        self.header = header
        self.revision = revision
        self.sizeBytes = sizeBytes
        self.location = location
    }
}

// MARK: - 错误

/// 持久化 seam 的稳定失败(errors.ts):每个 case 对应 DSH 一个错误类,消息文本逐字。
public enum SessionPersistenceError: Error, Sendable, CustomStringConvertible {
    /// 请求的会话身份没有本调用方可见的持久化日志(errors.ts:13-19)。
    case notFound(sessionId: SessionId)
    /// `create` 撞上了这个后端里已存在的会话身份(errors.ts:22-28)。
    case alreadyExists(sessionId: SessionId)
    /// 写 open 发现会话已绑在一个活跃写句柄上(errors.ts:31-37)。
    case alreadyOwned(sessionId: SessionId)
    /// 在读句柄上调了改写操作(`append`/`flush`)(errors.ts:40-49)。
    case readOnly(sessionId: SessionId, operation: String)
    /// 写句柄的所有权永久丢失(errors.ts:59-65);随附的进程内后端不会抛它,声明给跨进程租约层。
    case ownershipLost(sessionId: SessionId)
    /// close 之后又调了句柄操作(errors.ts:68-77)。
    case handleClosed(sessionId: SessionId, operation: String)
    /// 成功读回的持久化内容没通过校验(errors.ts:93-102):真损坏。
    case corruption(String)
    /// 日志完好,但本构建无法忠实解读(errors.ts:111-121):头版本不受支持,或事件类型不认识。
    case formatUnsupported(message: String, location: SessionLocation?)
    /// Vela 自有:扁平布局(`<root>/<id>.jsonl`)要求会话 id 能直接当文件名用,不能的当场拒绝。
    /// DSH 的对应物是 encodeSegment 的逐字转义(format.ts:202-217);Vela 不改写文件名,只收安全 id。
    case invalidSessionId(SessionId)
    /// Vela 自有:接续盘上已有的会话(接线 `SessionPersistenceBinding.attach`)时,要发布的活会话
    /// 不是盘上那场的延续——事件不是以盘上事件开头,或头、继承前缀长度与盘上存的不同。
    case attachMismatch(message: String)

    public var description: String {
        switch self {
        case .notFound(let sessionId): return "session \"\(sessionId)\" not found"
        case .alreadyExists(let sessionId): return "session \"\(sessionId)\" already exists"
        case .alreadyOwned(let sessionId): return "session \"\(sessionId)\" is already owned by an active write handle"
        case .readOnly(let sessionId, let operation):
            return "session \"\(sessionId)\": \(operation) is not available on a read handle"
        case .ownershipLost(let sessionId):
            return "session \"\(sessionId)\": write ownership was lost; close this handle and reopen"
        case .handleClosed(let sessionId, let operation):
            return "session \"\(sessionId)\": \(operation) on a closed handle"
        case .corruption(let message): return message
        case .formatUnsupported(let message, _): return message
        case .invalidSessionId(let sessionId):
            return "session id \"\(sessionId)\" cannot be used as a session file name"
        case .attachMismatch(let message): return message
        }
    }
}

/// 多个失败一起报的聚合错误:对应 DSH 的 `AggregateError`(回滚失败与原错误并报
/// index.ts:1708-1710;flushAll 命名每个失败的会话 storage.ts:568-583)。
public struct SessionAggregateError: Error, Sendable, CustomStringConvertible {
    /// 给人看的一句话,说明哪一步的哪些失败。
    public let message: String
    /// 全部成员错误,按发现顺序。
    public let errors: [Error]

    public init(message: String, errors: [Error]) {
        self.message = message
        self.errors = errors
    }

    public var description: String {
        let joined = errors.map { String(describing: $0) }.joined(separator: ", ")
        return "\(message): [\(joined)]"
    }
}

/// 方向感知的格式拒绝文本(errors.ts:133-137):新版本叫人升级 harness,旧版本明说没有升级路径;
/// 用户看到的必须是「升级 harness」,绝不能是「损坏」。
/// 逻辑头里的版本号是整数,走整数入口。
public func sessionFormatVersionRefusal(_ id: SessionId, _ version: Int) -> String {
    version > SESSION_FORMAT_VERSION
        ? "session \"\(id)\" uses log format v\(version), but this harness reads only v\(SESSION_FORMAT_VERSION): the log was written by a newer harness — upgrade the harness to open it"
        : "session \"\(id)\" uses log format v\(version), older than the supported v\(SESSION_FORMAT_VERSION), and this build ships no upgrade path for it"
}

/// 头行里的版本号是 JSON 数字,原样进来:拒绝消息照 DSH(format.ts:343-349)拿数字直接进
/// 模板字符串,不做可能 trap 的整数转换——`1e300` 之类读文件的字节不能有让进程崩掉的力量。
/// 能整成整数的照旧打成整数文本,其余(`1.5`、`1e300`)打成数字本来的样子;方向判断也照
/// DSH 用原始数字比,`0.5` 算旧、`1.5` 算新。
public func sessionFormatVersionRefusal(_ id: SessionId, _ version: Double) -> String {
    let text: String
    if let integer = Int(exactly: version) {
        text = "\(integer)"
    } else {
        text = "\(version)"
    }
    return version > Double(SESSION_FORMAT_VERSION)
        ? "session \"\(id)\" uses log format v\(text), but this harness reads only v\(SESSION_FORMAT_VERSION): the log was written by a newer harness — upgrade the harness to open it"
        : "session \"\(id)\" uses log format v\(text), older than the supported v\(SESSION_FORMAT_VERSION), and this build ships no upgrade path for it"
}

// MARK: - 句柄

/// 通往一场已存储会话的一条打开通道(handle.ts:45-117)。句柄是单持有者状态,不是共享服务:
/// `read` 绝不回退到本句柄已观察过的状态之前;写句柄读得到自己成功的追加;`close()` 是唯一的
/// 拆除(幂等、不可取消)。closed 之后的每个操作抛 `SessionHandleClosedError`。
/// 跨句柄的新鲜度:一旦写句柄上的 `append` 或 `flush` 应答,本后端实例上之后开始的每一次读——
/// 任何句柄或经 `stat`/`list`——至少观察到那个前缀;与变更并发的读只承诺合法连续前缀。
public protocol SessionHandle: Sendable {
    /// 本句柄指向的已存储会话。
    var id: SessionId { get }
    /// 建在 `create`/`open` 时的不可变存储头。
    var header: SessionHeader { get }
    /// 与日志一同存储的分叉继承前缀的精确长度;`header.isSeeded` 为 false 时是 0。
    /// 存储元数据与每个正文读配对,永不进可回放的事件日志(handle.ts:63-69)。
    var inheritedEventCount: SessionLogOffset { get }
    /// 本句柄能否改写日志。
    var access: SessionAccess { get }

    /// 读合法连续逻辑日志的一段(handle.ts:73-83)。切片是合法的日志前缀段:撕裂的物理尾巴
    /// 绝不返回;本句柄上的重复读绝不观察到比先前读更旧的状态。
    /// - Parameters:
    ///   - offset: 起始逻辑 seq;nil 从 0 开始。
    ///   - length: 最多返回几条;nil 取到日志尾。offset 在终点或之后返回空列表。
    func read(offset: Int?, length: Int?) async throws -> [SessionEvent]

    /// 追加接排当前逻辑终点的一批(handle.ts:85-97):第一条的 `seq` 必须等于存储的下一个序号;
    /// 已提交的事件永不重写。持久化尽力而为:应答时这批已接纳、有序、对本后端实例的读可见,
    /// 但只有应答的 `flush` 承诺崩溃后还在——后端可以把物理写缓冲在 append 之后。
    /// 读句柄抛 `SessionReadOnlyError`;写所有权丢了抛 `SessionOwnershipLostError`。
    func append(_ events: [SessionEvent]) async throws

    /// 缓冲一条发布的活跃事件(storage.ts:279-286 的路由面;DSH 把它放在后端包内,这里进契约
    /// 是因为活日志的接线是独立对象):事件按序进写 behind 缓冲,首条待写事件开批窗口,后来的
    /// 不延长。路由不阻塞生产方;到期排空的失败经 `reportBackgroundFailure` 报告,事件按序
    /// 保留,下一次排空重试并响亮拒绝。
    func enqueueLive(_ event: SessionEvent, reportBackgroundFailure: @escaping @Sendable (Error) -> Void)

    /// 排空写 behind 缓冲(storage.ts:293-321 的对应物,DSH 里是后端私有的 drainLive):
    /// 把路由进来的活跃事件经变更链尽力写入。它不承诺持久化——`flush` 才是屏障。
    func drainLive() async throws

    /// 持久化屏障——唯一承诺存储的操作(handle.ts:99-109):应答时每个已确认的追加都持久了,
    /// 会话对其他进程物化了;显式 flush 的空会话在这里变成可持久列出。读句柄抛
    /// `SessionReadOnlyError`。
    func flush() async throws

    /// 释放句柄(handle.ts:111-116):读句柄释放本地资源;写句柄先完成待落的持久化再释放写所有权。
    /// 幂等、异步、刻意不可取消。
    func close() async throws
}

extension SessionHandle {
    /// 读整段日志(offset/length 用契约里的缺省)。
    public func read() async throws -> [SessionEvent] {
        try await read(offset: nil, length: nil)
    }
}

// MARK: - 服务契约

/// 按句柄寻址的持久只追加会话存储(index.ts:209-366)。可见性:`create` 应答之刻起,本进程经
/// `stat`/`list`/`open` 就能看到这场会话,即便后端把物理实体化推迟到第一次 append 或 flush
/// (纯粹的优化);其他进程只能看到已实体化的会话,崩溃前从未实体化的会话等于从未存在;
/// `SessionHandle.flush` 强制实体化。
public protocol SessionPersistence: Sendable {
    /// 新建一场已存储会话并取得它的写所有权(index.ts:293-309)。创建失败释放已取得的写所有权;
    /// 已提交的历史照旧存储。id 已存在抛 `SessionAlreadyExistsError`。
    /// - Parameters:
    ///   - header: 要存储的不可变头(version、id、cwd、谱系)。
    ///   - inheritedEventCount: 分叉继承前缀的精确长度;`header.isSeeded` 时必给,否则不给或给 0。
    func create(header: SessionHeader, inheritedEventCount: SessionLogOffset?) async throws -> any SessionHandle

    /// 打开一场已存储的会话(index.ts:311-326):读句柄不取所有权,可在另一句柄(或另一进程)
    /// 持有写时工作;写原子认领单写者所有权,已有活跃持有者抛 `SessionAlreadyOwnedError`。
    func open(_ id: SessionId, access: SessionAccess) async throws -> any SessionHandle

    /// 一个持久化屏障排空本实例的全部活跃写句柄(index.ts:328-339):每个句柄路由的活跃事件
    /// 持久排空、各自物化,与该句柄自己的 `flush` 等价。并发关闭的句柄算已 flush(close 自己排空);
    /// 聚合命名每个 flush 失败的会话,其余句柄照常 flush。
    func flush() async throws

    /// 观察一场已存储会话,不读事件正文、不取所有权(index.ts:341-358)。修订令牌的可比范围见
    /// `SessionPersistenceRevision`;它在 open、read、resume 中不起任何作用。会话不存在返回 nil。
    func stat(_ id: SessionId) async throws -> SessionPersistenceSnapshot?

    /// 列出本进程可见的每一场已存储会话,不承诺顺序(index.ts:360-365)。
    func list() async throws -> [SessionPersistenceSnapshot]
}

// MARK: - 存储合同(storage-contract.ts)

/// 拒绝与请求的会话身份不绑定的存储元数据(storage-contract.ts:35-39)。
public func assertStoredId(_ id: SessionId, _ meta: SessionHeader) throws {
    if meta.id != id {
        throw SessionPersistenceError.corruption(
            "stored session identity mismatch: requested \"\(id)\", header contains \"\(meta.id)\"")
    }
}

/// 拒绝还没还原成当前逻辑格式的头(storage-contract.ts:46-53)。拒绝文本在给出了产物位置时
/// 附上原始日志路径(storage-contract.ts:22-28 的 unsupported)。
public func assertVersion(_ meta: SessionHeader, location: SessionLocation?) throws {
    if meta.version != SESSION_FORMAT_VERSION {
        throw SessionPersistenceError.formatUnsupported(
            message: formatRefusal(sessionFormatVersionRefusal(meta.id, meta.version), location),
            location: location)
    }
}

/// 格式拒绝文本的统一收尾:指得出产物就附上原始日志路径(storage-contract.ts:22-28)。
func formatRefusal(_ reason: String, _ location: SessionLocation?) -> String {
    location == nil ? reason : "\(reason) (raw log: \(location!.path))"
}

/// 拒绝没有连续接上存储日志的批次(storage-contract.ts:174-180);消息文本逐字。
public func assertContiguous(_ id: SessionId, _ events: [SessionEvent], _ cursor: Int) throws {
    for (index, event) in events.enumerated() {
        if event.seq.value != cursor + index {
            throw SessionPersistenceError.corruption(
                "append seq mismatch for \"\(id)\": expected \(cursor + index) at index \(index), got \(event.seq)")
        }
    }
}

/// fail-closed 的事件词表门(storage-contract.ts:69-104 的 Vela 版):目录之外又没标
/// `ignorable` 的事件拒绝解读——静默跳过一条未知的必需要件会重建出错会的会话。
/// 已解码的重复校验在 Swift 里由解码器本身承担(不认识的类型当场抛),这里保留同一道门
/// 给读回的事件数组;DSH 对 request/header 旧「fallback」原因的退役形状检查不搬:
/// Vela 第一版格式没有退役形状(storage-contract.ts:83-93)。
public func validateStoredEvents(meta: SessionHeader, events: [SessionEvent], location: SessionLocation?) throws {
    for event in events {
        if !SessionEventData.knownEventTypes.contains(event.type), event.ignorable != true {
            let reason = "session \"\(meta.id)\" contains event type \"\(event.type)\" (seq \(event.seq)) unknown to this harness and not marked ignorable; refusing to interpret the log — it was likely written by a newer harness"
            throw SessionPersistenceError.formatUnsupported(
                message: formatRefusal(reason, location), location: location)
        }
    }
    // 逐条跑 adoptSessionEvent(core/session/src/index.ts:102-128)的纯校验半边:载荷级规矩、
    // surface 资格与标记(surfaceOpOf,surface.ts:288-309:产消息的五种事件必须带 surfaceOp,
    // 其余事件不许带 surfaceOp / sourceEventSeqs)、sourceEventSeqs 的事件本地合同与替换两端
    // 早于本事件(validateSurfaceMetadata,surface.ts:361-367)。涉及整段日志的历史关系
    // (替换定位、被遮蔽覆盖)由回放进 SessionLog 的构造期校验承担,不在这里重复。
    // 外来或损坏的文件在存储层就拒:消息带事件类型,经外层补上原始日志路径。
    for event in events {
        do {
            try validateSessionEventData(event, subject: "session event at seq \(event.seq)")
            _ = try validateSurfaceMetadata(event)
            try assertMessageEventShape(event, subject: "session event at seq \(event.seq)")
        } catch {
            // 位置随路径进消息(指得出产物就附上原始日志路径,与格式拒绝同款收尾)。
            throw SessionPersistenceError.corruption(formatRefusal(
                "stored session \"\(meta.id)\" failed validation: \(String(describing: error))", location))
        }
    }
}
