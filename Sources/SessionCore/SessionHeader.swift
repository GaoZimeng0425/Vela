import Foundation

// 会话头:对应 DSH core/session/src/types.ts:65-171(SessionHeader、SessionHeaderMeta、
// SESSION_FORMAT_VERSION)与 validation.ts:535-547 的 buildSessionHeader。
// 会话头是存储元数据,不进事件日志:版本、id、创建时刻、cwd、父会话、来源、委托深度等。
// 字段与 DSH 相同;`version` 是 Vela 自己的第一版格式(取 1,不用 DSH 的 4)。

/// 当前逻辑格式的版本号,写进每个新建的会话头(DSH `SESSION_FORMAT_VERSION`,Vela 第一版取 1)。
public let SESSION_FORMAT_VERSION = 1

/// 非普通顶层会话的持久化分类(DSH `SessionOrigin`):`subagent` 是子代理,`side` 是旁支会话,
/// `rewind` 是「回退」后顶替来源的那种子会话(DSH 2026-12-01 加的;Vela 不产出,只为读得懂)。
/// 缺省就是普通会话。这只是呈现元数据,不代表会话可以续写。
public enum SessionOrigin: String, Sendable, Codable, Equatable {
    case subagent
    case side
    case rewind
}

/// Vela 自有的一场会话的属性。这是核心类型里唯一的 Vela 字段:决策记录 ADR-0033 5.3 定了
/// 「核心事件的字段与 DSH 相同,不往里加 Vela 字段」,但会话头在 DSH 里本来就是各部署放
/// 自有元数据的地方(父会话、来源、委托深度并列),任务的属性(任务号、档案、触发序号、
/// 根序号)放这里与它们并列,不污染事件词表。
public struct VelaSessionHeader: Sendable, Equatable, Codable {
    /// 会话的用途分类(对话、干活任务等),由上层定值。
    public var kind: String
    /// 这场会话用的模型,还没有时为 nil。
    public var model: String?
    /// 会话所属的前台应用,还没有时为 nil。
    public var frontApp: String?
    /// 干活任务的任务属性。
    public var taskRun: TaskRunHeader?

    public init(kind: String, model: String? = nil, frontApp: String? = nil, taskRun: TaskRunHeader? = nil) {
        self.kind = kind
        self.model = model
        self.frontApp = frontApp
        self.taskRun = taskRun
    }
}

/// 一件干活任务在会话头里的属性(ADR-0033 5.3:任务号、档案、触发序号、根序号)。
public struct TaskRunHeader: Sendable, Equatable, Codable {
    /// 任务号。
    public var taskID: String
    /// 任务档案。
    public var profile: String
    /// 触发这条任务的输入事件的序号。
    public var triggerSeq: Int
    /// 任务根(第一次触发)的序号。
    public var rootSeq: Int

    public init(taskID: String, profile: String, triggerSeq: Int, rootSeq: Int) {
        self.taskID = taskID
        self.profile = profile
        self.triggerSeq = triggerSeq
        self.rootSeq = rootSeq
    }
}

/// 经过校验的不可变存储元数据,放在事件日志之外(DSH `SessionHeader`)。
/// 落盘时是文件首行;`id` 与日志所属会话一致。
public struct SessionHeader: Sendable, Equatable, Codable {
    /// 当前逻辑格式版本,新建时从 `SESSION_FORMAT_VERSION` 取。
    public var version: Int
    /// 会话的 id(与 `SessionLog.id` 一致)。
    public var id: SessionId
    /// 创建时刻,非负的 Unix 毫秒。
    public var createdAt: Int64
    /// 创建会话时的工作目录(绝对路径),没有时省略。
    public var cwd: String?
    /// 子代理会话的直接创建者,或旁支会话的来源;普通分叉省略。单独出现不代表是子代理,看 `origin`。
    public var parentSession: SessionId?
    /// 是否带有分叉继承的事件前缀。精确的前缀长度是会话状态(`inheritedEventCount`),不放头里。
    public var isSeeded: Bool
    /// 产品分类:`subagent` 子代理,`side` 旁支;缺省是普通会话。
    public var origin: SessionOrigin?
    /// 委托深度:顶层缺省(零),子代理是父深度 + 1。落盘是为了重启后递归预算还在。
    public var delegationDepth: Int?
    /// 组成这场会话的 agent 预设的 id;预设决定工具与提示词,恢复时换了预设会重放出模型已无法
    /// 执行的历史,所以要持久化。
    public var agentPreset: String?
    /// Vela 自有的一场会话的属性(见 `VelaSessionHeader` 的注释)。
    public var vela: VelaSessionHeader?

    public init(version: Int = SESSION_FORMAT_VERSION,
                id: SessionId,
                createdAt: Int64,
                cwd: String? = nil,
                parentSession: SessionId? = nil,
                isSeeded: Bool = false,
                origin: SessionOrigin? = nil,
                delegationDepth: Int? = nil,
                agentPreset: String? = nil,
                vela: VelaSessionHeader? = nil) {
        self.version = version
        self.id = id
        self.createdAt = createdAt
        self.cwd = cwd
        self.parentSession = parentSession
        self.isSeeded = isSeeded
        self.origin = origin
        self.delegationDepth = delegationDepth
        self.agentPreset = agentPreset
        self.vela = vela
    }
}

/// 调用方提供的存储字段,`buildSessionHeader` 把它们并进新的会话头(DSH `SessionHeaderMeta`)。
/// `isSeeded` 标记分叉血统;只给种子事件不算继承,必须同时给 `isSeeded: true`。
public struct SessionHeaderMeta: Sendable, Equatable, Codable {
    public var cwd: String?
    public var parentSession: SessionId?
    public var createdAt: Int64?
    public var isSeeded: Bool?
    public var origin: SessionOrigin?
    public var delegationDepth: Int?
    public var agentPreset: String?
    public var vela: VelaSessionHeader?

    public init(cwd: String? = nil,
                parentSession: SessionId? = nil,
                createdAt: Int64? = nil,
                isSeeded: Bool? = nil,
                origin: SessionOrigin? = nil,
                delegationDepth: Int? = nil,
                agentPreset: String? = nil,
                vela: VelaSessionHeader? = nil) {
        self.cwd = cwd
        self.parentSession = parentSession
        self.createdAt = createdAt
        self.isSeeded = isSeeded
        self.origin = origin
        self.delegationDepth = delegationDepth
        self.agentPreset = agentPreset
        self.vela = vela
    }
}

/// 组一个新会话的头:当前格式版本、`createdAt`(缺省取当前时间)、`isSeeded`(缺省 false)与
/// 其余给定字段。结果不再校验,由构造 `SessionLog` 的人校验。
/// // DSH core/session/src/validation.ts:535-547
public func buildSessionHeader(_ id: SessionId, _ meta: SessionHeaderMeta? = nil) -> SessionHeader {
    SessionHeader(
        version: SESSION_FORMAT_VERSION,
        id: id,
        createdAt: meta?.createdAt ?? currentEpochMilliseconds(),
        cwd: meta?.cwd,
        parentSession: meta?.parentSession,
        isSeeded: meta?.isSeeded ?? false,
        origin: meta?.origin,
        delegationDepth: meta?.delegationDepth,
        agentPreset: meta?.agentPreset,
        vela: meta?.vela,
    )
}

/// 当前时刻的 Unix 毫秒。事件上的 `time` 与会话头的 `createdAt` 都用它(DSH 的 `Date.now()`)。
public func currentEpochMilliseconds() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
}
