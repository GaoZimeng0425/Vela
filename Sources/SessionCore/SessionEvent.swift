import Foundation

// 事件信封与词表:对应 DSH core/session/src/types.ts(SessionEventMap、SessionEvent、SurfaceOp、
// PluginRecord)与 core/session/src/surface.ts:155-220(validateSessionEventData)、
// validation.ts:94-348(信封与消息形状校验)。
// DSH 的事件类型表是开放的(各包声明合并往里加);Vela 的产出方都在同一个构建里,收成枚举,
// 每种事件一个 case(ADR-0033 5.2)。`type` 计算属性的值与 DSH 的事件类型字符串逐字相同。
// hook/invoked、hook/result 不搬:DSH 只给外接命令式钩子写,循环的原生闭包不写记录
// (experimental/hook-protocol/src/types.ts:19-45)。

// MARK: - surface 标记

/// 一条事件怎么进入有序 surface(types.ts:450-465):
/// - append:加进尾——用户/助手/工具消息的常规路径。
/// - replace:把 surface 上 startSeq(含)到 endSeq(含)的节点换成这个节点;两端都必须是
///   当前 surface 节点;新节点的 `sourceEventSeqs` 必须覆盖全部被遮蔽节点。压缩用;任何
///   会替换 surface 的生产方都可用。
public enum SurfaceOp: Sendable, Equatable {
    case append
    case replace(startSeq: SessionSeq, endSeq: SessionSeq)

    /// 从 JSONValue 逐字校验形状后构造(DSH surface.ts:271-309:replace 必须恰好三个键
    /// op/startSeq/endSeq,op 逐字 "replace";两端是非负整数)。线上形状:字符串 "append"
    /// 或对象 {"op":"replace","startSeq":N,"endSeq":N}。报错分两档,文本照 DSH:
    /// 根本不是 append 也不是对象,是「无效的 surfaceOp」;是对象但不是合法的 replace,是「无效的 replace」。
    init(validating value: JSONValue, eventType: String) throws {
        if case .string(let s) = value {
            guard s == "append" else {
                throw SessionError.surfaceContract("session event \"\(eventType)\" carries an invalid surfaceOp")
            }
            self = .append
            return
        }
        guard case .object(let dict) = value else {
            throw SessionError.surfaceContract("session event \"\(eventType)\" carries an invalid surfaceOp")
        }
        func isReplaceShape(_ dict: [String: JSONValue]) -> Bool {
            guard dict.count == 3, case .string("replace")? = dict["op"] else { return false }
            for key in ["startSeq", "endSeq"] {
                guard case .number(let n)? = dict[key], Int(exactly: n) != nil, n >= 0 else { return false }
            }
            return true
        }
        guard isReplaceShape(dict) else {
            throw SessionError.surfaceContract("session event \"\(eventType)\" carries an invalid replace surfaceOp")
        }
        let start = try SessionEvent.seqValue(dict["startSeq"], context: "surfaceOp.startSeq")
        let end = try SessionEvent.seqValue(dict["endSeq"], context: "surfaceOp.endSeq")
        self = .replace(startSeq: start, endSeq: end)
    }

    private enum CodingKeys: String, CodingKey {
        case op, startSeq, endSeq
    }
}

// 只编码不解码:解码 surfaceOp 必须带着它所属事件的类型名校验(DSH surface.ts:303-309 的
// 报错带真实类型),而裸解码拿不到类型——信封的解码(SessionEvent.init(from:))先解出 type
// 再调 `SurfaceOp(validating:eventType:)`,是唯一的读入口;裸的解码器只会以空类型名报错。
extension SurfaceOp: Encodable {
    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .append:
            var container = encoder.singleValueContainer()
            try container.encode("append")
        case .replace(let startSeq, let endSeq):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("replace", forKey: .op)
            try container.encode(startSeq.value, forKey: .startSeq)
            try container.encode(endSeq.value, forKey: .endSeq)
        }
    }
}

// MARK: - 插件记录口子

/// Vela 自有事件的载荷(type 与 JSON 数据),对应 DSH 的 `appendPluginRecord`/`PluginRecord`。
/// 这种事件一律 `ignorable == true`:读者不认识类型时保留并跳过,不进模型历史,分叉与恢复
/// 随日志原样带走(DSH session-store/index.ts:112-176)。Vela 自有事件(门控、听写等)以后都走这个口子,
/// 类型名以 `vela/` 开头(ADR-0033 5.3);DSH 对记录类型名有 `plugin:` 语法校验,
/// Vela 用自己的词表,不搬那条语法,只要求类型名非空。
public struct PluginRecord: Sendable, Equatable {
    /// 记录的类型名,由事件的产出方定。
    public var type: String
    /// JSON 载荷,进日志前已快照。
    public var data: JSONValue

    public init(type: String, data: JSONValue) {
        self.type = type
        self.data = data
    }
}

// MARK: - 事件载荷

/// 开轮:`turn` 在循环认领排队输入或跑步前打开(types.ts:284-292)。被拦、空输入、取消或失败
/// 可以一步都没有就关轮。
public struct TurnStartData: Sendable, Equatable, Codable {
    public var turn: Int

    public init(turn: Int) { self.turn = turn }
}

/// 关轮,带收尾原因(types.ts:294-301)。没有进过步的轮没有 step/start 或 step/end。
public struct TurnEndData: Sendable, Equatable, Codable {
    public var turn: Int
    public var reason: TurnEndReason

    public init(turn: Int, reason: TurnEndReason) {
        self.turn = turn
        self.reason = reason
    }
}

/// 开步:`turn` 的第 `step` 步——一次模型调用加它要的工具执行(types.ts:302)。
public struct StepStartData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int

    public init(turn: Int, step: Int) {
        self.turn = turn
        self.step = step
    }
}

/// 关步(types.ts:303)。
public struct StepEndData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int

    public init(turn: Int, step: Int) {
        self.turn = turn
        self.step = step
    }
}

/// developer 消息事件:turn、step、消息与它引用的更早请求头(types.ts:312-320)。
public struct DeveloperMessageData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int
    public var message: DeveloperMessage
    /// 每个 tool-addition 引用的更早 `request/header`;有新增时必须给,没有新增时必须不给。
    public var headerSeq: SessionSeq?

    public init(turn: Int, step: Int, message: DeveloperMessage, headerSeq: SessionSeq? = nil) {
        self.turn = turn
        self.step = step
        self.message = message
        self.headerSeq = headerSeq
    }
}

/// 系统消息事件(types.ts:330-332)。第一次接纳的组装占住第 0 号节点,内容为空也算;
/// 后续的接纳独立于路由能力追加新段或变化段;空系统节点留在 surface 但不产生模型消息。
public struct SystemMessageData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int
    public var message: SystemMessage

    public init(turn: Int, step: Int, message: SystemMessage) {
        self.turn = turn
        self.step = step
        self.message = message
    }
}

/// 助手消息事件(types.ts:333-351):一步的完整助手消息(派生历史用它),带上适配器报告的
/// `usage`(没有单独的用量记录);被打断的流把已交付的文本/推理前缀定稿为这条事件,
/// `interrupted: true` 区分该前缀。
public struct AssistantMessageData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int
    public var message: AssistantMessage
    /// 精确的带时点模型流,按增量边界打包。
    public var stream: [AssistantStreamRecord]
    public var usage: TokenUsage?
    /// 只写 true。
    public var interrupted: Bool?

    public init(turn: Int, step: Int, message: AssistantMessage, stream: [AssistantStreamRecord], usage: TokenUsage? = nil, interrupted: Bool? = nil) {
        self.turn = turn
        self.step = step
        self.message = message
        self.stream = stream
        self.usage = usage
        self.interrupted = interrupted
    }
}

/// 一次没产出 surface 消息的模型尝试(types.ts:352-356):失败、重试、取消或流出错但已结算。
public struct AssistantAttemptData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int
    public var stream: [AssistantStreamRecord]

    public init(turn: Int, step: Int, stream: [AssistantStreamRecord]) {
        self.turn = turn
        self.step = step
        self.stream = stream
    }
}

/// 模型请求的一次工具调用(types.ts:357-363):name 与模型原样的 `arguments` JSON 字符串
/// (不解析);callId 与 tool/result 配对。
public struct ToolCallData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int
    public var callId: ToolCallId
    public var name: String
    public var arguments: String

    public init(turn: Int, step: Int, callId: ToolCallId, name: String, arguments: String) {
        self.turn = turn
        self.step = step
        self.callId = callId
        self.name = name
        self.arguments = arguments
    }
}

/// 工具结果事件载荷里的失败身份与给用户的原始原因;在模型内容之外,
/// 只许消息带 `isError: true` 时出现(types.ts:379-385)。
public struct ToolResultError: Sendable, Equatable, Codable {
    public var name: String
    public var code: String
    public var reason: String?

    public init(name: String, code: String, reason: String? = nil) {
        self.name = name
        self.code = code
        self.reason = reason
    }
}

/// 工具结果事件(types.ts:364-386):给模型的结果、可选的内部失败身份与原因、可选的工具私有
/// `meta` 展示载荷。`meta` 对核心不透明,但必须能无损转 JSON。
public struct ToolResultData: Sendable, Equatable, Codable {
    public var turn: Int
    public var step: Int
    public var message: ToolResultMessage
    public var error: ToolResultError?
    public var meta: JSONValue?

    public init(turn: Int, step: Int, message: ToolResultMessage, error: ToolResultError? = nil, meta: JSONValue? = nil) {
        self.turn = turn
        self.step = step
        self.message = message
        self.error = error
        self.meta = meta
    }
}

/// `request/header` 事件:下一笔请求的完整头,在步内、派发前追加;只进日志,
/// 最新的快照重建请求头(types.ts:387-397)。
public struct RequestHeaderData: Sendable, Equatable, Codable {
    public var header: EpochHeader
    public var reason: RequestHeaderReason
    /// 这笔请求开启一条独立的模型消息序列,与 reason 无关;只写 true。
    public var startsSeries: Bool?

    public init(header: EpochHeader, reason: RequestHeaderReason, startsSeries: Bool? = nil) {
        self.header = header
        self.reason = reason
        self.startsSeries = startsSeries
    }
}

/// 分叉与恢复历史的分隔标记(types.ts:398-429)。只有日志构造与分叉能写;
/// 带标记的 `{ inherited: true }` 是分叉继承切点,不带的是普通恢复/回放的生命周期边界。
public struct SessionEndSeedData: Sendable, Equatable, Codable {
    /// 只写 true。
    public var inherited: Bool?

    public init(inherited: Bool? = nil) {
        self.inherited = inherited
    }
}

/// 收件口的两格目标(core/agent/src/types.ts:40)。
public enum InboxTarget: String, Sendable, Codable, Equatable {
    case nextTurn = "next-turn"
    case nextStep = "next-step"
}

/// 收件口改动的结局;`canceled` 是作废(core/agent/src/types.ts:121-148)。
public enum InboxSpliceOutcome: String, Sendable, Codable, Equatable {
    case canceled
}

/// 收件口的一次改动(core/agent/src/types.ts:121-148):先校验位置与条数,再改队列。
/// 只移除、没带 `outcome` 的是「读走」;带 `outcome: canceled` 的是作废。
public struct InboxSplice: Sendable, Equatable, Codable {
    /// 改的是哪一格。
    public var target: InboxTarget
    /// 插入/移除的位置。
    public var start: Int
    /// 移除的条数;只插入时省略。
    public var removedCount: Int?
    /// 插入的用户消息。
    public var inserted: [UserMessage]
    public var outcome: InboxSpliceOutcome?

    public init(target: InboxTarget, start: Int, removedCount: Int? = nil, inserted: [UserMessage], outcome: InboxSpliceOutcome? = nil) {
        self.target = target
        self.start = start
        self.removedCount = removedCount
        self.inserted = inserted
        self.outcome = outcome
    }
}

/// 被遮蔽的 surface 区间两端(compaction/src/types.ts:51 的 shadowedRange)。
/// 这是 surface 位置跨度,不是数字区间:先发生的替换会在更老区间的位置上放进新的高序号
/// 节点,所以 start 可能大于 end。
public struct ShadowedRange: Sendable, Equatable, Codable {
    public var start: SessionSeq
    public var end: SessionSeq

    public init(start: SessionSeq, end: SessionSeq) {
        self.start = start
        self.end = end
    }
}

/// 压缩开始:只进日志,持有锁直到 compaction/end(compaction/src/types.ts:32-37)。
/// `turn` 是 null(独立的跨轮手动事务)或严格包住这次压缩的轮号;null 照 DSH 写成显式的
/// `"turn": null`,省略与 null 在线上不是同一种形状。
public struct CompactionStartData: Sendable, Equatable, Codable {
    public var compactionId: String
    public var sourceCommandId: String?
    public var turn: Int?

    public init(compactionId: String, sourceCommandId: String? = nil, turn: Int? = nil) {
        self.compactionId = compactionId
        self.sourceCommandId = sourceCommandId
        self.turn = turn
    }

    private enum CodingKeys: String, CodingKey {
        case compactionId, sourceCommandId, turn
    }
}

extension CompactionStartData {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.compactionId = try container.decode(String.self, forKey: .compactionId)
        self.sourceCommandId = try container.decodeIfPresent(String.self, forKey: .sourceCommandId)
        self.turn = try container.decodeIfPresent(Int.self, forKey: .turn)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(compactionId, forKey: .compactionId)
        try container.encodeIfPresent(sourceCommandId, forKey: .sourceCommandId)
        try container.encode(turn, forKey: .turn)
    }
}

/// 压缩完成:摘要、它的输入与模型调用事实——只进日志,没有 surfaceOp
/// (compaction/src/types.ts:38-88)。真正的 surface 替换由紧随其后的 `user/message` 事件做,
/// 那条邻接关系是合同:被遮蔽的计价字段就是替换的影子价。
public struct CompactionSummaryData: Sendable, Equatable, Codable {
    public var compactionId: String
    public var sourceCommandId: String?
    public var summary: [ContentBlock]
    public var shadowedRange: ShadowedRange
    /// 被遮蔽的全部 surface 节点,按 surface 顺序。
    public var shadowedSeqs: [SessionSeq]
    public var shadowedTokenCount: Int
    /// 写摘要的提供方路由。
    public var provider: String
    /// 写摘要的模型——让「这条摘要是谁写的」有持久的答案。
    public var model: String
    /// 摘要调用给的生成上限,有才给。
    public var maxTokens: Int?
    /// 摘要请求的提供方用量,发出才给。
    public var usage: TokenUsage?
    /// 完整的提供方输出(后端安全投影之前);标记了 llmStreamCall 的一次性调用必带。
    public var rawOutput: [ContentBlock]?
    /// true 表示这次摘要能通过 LLM 接缝定位到唯一一次调用;不标记的摘要可省略 rawOutput。
    public var llmStreamCall: Bool?

    public init(compactionId: String,
                sourceCommandId: String? = nil,
                summary: [ContentBlock],
                shadowedRange: ShadowedRange,
                shadowedSeqs: [SessionSeq],
                shadowedTokenCount: Int,
                provider: String,
                model: String,
                maxTokens: Int? = nil,
                usage: TokenUsage? = nil,
                rawOutput: [ContentBlock]? = nil,
                llmStreamCall: Bool? = nil) {
        self.compactionId = compactionId
        self.sourceCommandId = sourceCommandId
        self.summary = summary
        self.shadowedRange = shadowedRange
        self.shadowedSeqs = shadowedSeqs
        self.shadowedTokenCount = shadowedTokenCount
        self.provider = provider
        self.model = model
        self.maxTokens = maxTokens
        self.usage = usage
        self.rawOutput = rawOutput
        self.llmStreamCall = llmStreamCall
    }
}

/// 压缩结束:释放锁;owner 与 compaction/start 匹配,`error` 记一次失败的尝试
/// (compaction/src/types.ts:89-93)。turn 的 null 同 start,显式写。
public struct CompactionEndData: Sendable, Equatable, Codable {
    public var compactionId: String
    public var sourceCommandId: String?
    public var turn: Int?
    public var error: String?

    public init(compactionId: String, sourceCommandId: String? = nil, turn: Int? = nil, error: String? = nil) {
        self.compactionId = compactionId
        self.sourceCommandId = sourceCommandId
        self.turn = turn
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case compactionId, sourceCommandId, turn, error
    }
}

extension CompactionEndData {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.compactionId = try container.decode(String.self, forKey: .compactionId)
        self.sourceCommandId = try container.decodeIfPresent(String.self, forKey: .sourceCommandId)
        self.turn = try container.decodeIfPresent(Int.self, forKey: .turn)
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(compactionId, forKey: .compactionId)
        try container.encodeIfPresent(sourceCommandId, forKey: .sourceCommandId)
        try container.encode(turn, forKey: .turn)
        try container.encodeIfPresent(error, forKey: .error)
    }
}

// MARK: - 收尾原因

/// 轮为什么结束(types.ts:190-231)。DSH 的七种:completed、aborted(带原因)、blocked、
/// error(带结构化失败)、max-tokens、interrupted(只有崩溃恢复写)、forked(只有分叉写);
/// 加 Vela 自有的两种(步数用尽、原地打转),走 DSH 给可合并扩展留的口子,线上形状与旧记录
/// 转换器原先借 `unknown` 写出来的一字不差(ADR-0033 第 11.3 节)。
public enum TurnEndReason: Sendable, Equatable {
    case completed
    /// 一个取消请求打断了活着的轮。
    case aborted(reason: TurnEndCancelCause)
    case blocked
    /// 轮失败了。`error` 总是结构化失败:LlmError 的事实原样,或其他错误按 UNKNOWN 码压平。
    case error(LlmFailure)
    /// 至少一步到了输出 token 上限,即便插件继续了这轮。
    case maxTokens
    /// 崩溃留下的开放轮事后补关:循环从不在活轮上发这个标记。
    case interrupted
    /// 分叉种子在源会话的开放轮处切断;只有分叉种子带这个标记。
    case forked
    /// 步数用尽:一轮走到步数墙(ADR-0024 4.4 第 3 条)。Vela 自有,线上 `{"kind":"step-limit"}`。
    case stepLimit
    /// 原地打转:连着几步的调用都被拦下,提前收口(ADR-0026)。Vela 自有,线上 `{"kind":"stuck"}`。
    case stuck
    /// 本构建不认识的收尾原因。这张表在 DSH 里可合并扩展,
    /// 所以不认识的照 DSH 放行:判别键与全部字段原样保留,不因此拒绝整条事件。
    case unknown(kind: String, fields: JSONValue)
}

/// 为什么取消一个活着的驱动(DSH `AgentCancelCause` + `TurnEndCancelCause`)。
/// `legacy` 是导入时原始记录没带原因的粗粒度取消。
public enum TurnEndCancelCause: Sendable, Equatable {
    case user
    case parent
    case hook(reason: String)
    case disposed
    case legacy
    /// 本构建不认识的取消原因,判别键与全部字段原样保留(与 `TurnEndReason.unknown` 同一个口子)。
    case unknown(kind: String, fields: JSONValue)
}

extension TurnEndReason: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, reason, error
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "completed": self = .completed
        case "blocked": self = .blocked
        case "max-tokens": self = .maxTokens
        case "interrupted": self = .interrupted
        case "forked": self = .forked
        case "step-limit": self = .stepLimit
        case "stuck": self = .stuck
        case "aborted": self = .aborted(reason: try container.decode(TurnEndCancelCause.self, forKey: .reason))
        case "error": self = .error(try container.decode(LlmFailure.self, forKey: .error))
        case let other:
            self = .unknown(kind: other, fields: try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .completed: try container.encode("completed", forKey: .kind)
        case .aborted(let cause):
            try container.encode("aborted", forKey: .kind)
            try container.encode(cause, forKey: .reason)
        case .blocked: try container.encode("blocked", forKey: .kind)
        case .error(let failure):
            try container.encode("error", forKey: .kind)
            try container.encode(failure, forKey: .error)
        case .maxTokens: try container.encode("max-tokens", forKey: .kind)
        case .interrupted: try container.encode("interrupted", forKey: .kind)
        case .forked: try container.encode("forked", forKey: .kind)
        case .stepLimit: try container.encode("step-limit", forKey: .kind)
        case .stuck: try container.encode("stuck", forKey: .kind)
        case .unknown(_, let fields):
            var single = encoder.singleValueContainer()
            try single.encode(fields)
        }
    }
}

extension TurnEndCancelCause: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "user": self = .user
        case "parent": self = .parent
        case "hook": self = .hook(reason: try container.decode(String.self, forKey: .reason))
        case "disposed": self = .disposed
        case "legacy": self = .legacy
        case let other:
            // 与 `TurnEndReason` 同一个口子:取消原因在 DSH 运行时不校验种类,不认识的照放行、原样保留。
            self = .unknown(kind: other, fields: try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .user: try container.encode("user", forKey: .kind)
        case .parent: try container.encode("parent", forKey: .kind)
        case .hook(let reason):
            try container.encode("hook", forKey: .kind)
            try container.encode(reason, forKey: .reason)
        case .disposed: try container.encode("disposed", forKey: .kind)
        case .legacy: try container.encode("legacy", forKey: .kind)
        case .unknown(_, let fields):
            var single = encoder.singleValueContainer()
            try single.encode(fields)
        }
    }
}

// MARK: - 事件数据(词表)

/// 日志一条事件的载荷。每种 DSH 核心词表事件一个 case;`type` 计算属性给出与 DSH 逐字相同的
/// 类型字符串。产消息的五种事件必须带 surfaceOp,其余事件两种 surface 元数据都不许带
/// (编译期由 DSH 的类型约束,这里在追加校验里落地)。
public enum SessionEventData: Sendable, Equatable {
    case turnStart(TurnStartData)
    case turnEnd(TurnEndData)
    case stepStart(StepStartData)
    case stepEnd(StepEndData)
    /// user 角色的模型可见消息:人的话、注入的上下文、目标续轮;载荷就是消息本身(types.ts:304-311)。
    case userMessage(UserMessage)
    case developerMessage(DeveloperMessageData)
    case systemMessage(SystemMessageData)
    case assistantMessage(AssistantMessageData)
    case assistantAttempt(AssistantAttemptData)
    case toolCall(ToolCallData)
    case toolResult(ToolResultData)
    case requestHeader(RequestHeaderData)
    /// 路由元数据,载荷就是 RequestContext 本身(types.ts:400-403)。
    case requestContext(RequestContext)
    case sessionEndSeed(SessionEndSeedData)
    /// 收件口的一次改动(core/agent/src/types.ts:121-148)。
    case agentInboxSpliced(InboxSplice)
    case compactionStart(CompactionStartData)
    case compactionSummary(CompactionSummaryData)
    case compactionEnd(CompactionEndData)
    /// 开放的口子:Vela 自有事件走这里,一律 ignorable(见 `PluginRecord`)。
    case plugin(PluginRecord)

    /// 事件类型字符串,与 DSH 的类型名逐字相同。
    public var type: String {
        switch self {
        case .turnStart: return "turn/start"
        case .turnEnd: return "turn/end"
        case .stepStart: return "step/start"
        case .stepEnd: return "step/end"
        case .userMessage: return "user/message"
        case .developerMessage: return "developer/message"
        case .systemMessage: return "system/message"
        case .assistantMessage: return "assistant/message"
        case .assistantAttempt: return "assistant/attempt"
        case .toolCall: return "tool/call"
        case .toolResult: return "tool/result"
        case .requestHeader: return "request/header"
        case .requestContext: return "request/context"
        case .sessionEndSeed: return "session/end-seed"
        case .agentInboxSpliced: return "agent/inbox/spliced"
        case .compactionStart: return "compaction/start"
        case .compactionSummary: return "compaction/summary"
        case .compactionEnd: return "compaction/end"
        case .plugin(let record): return record.type
        }
    }

    /// 本构建认识的事件类型全集(DSH known-event-types.ts 的 Vela 版)。持久化读取拒绝解释
    /// 含目录之外类型的日志,除非事件带 `ignorable` 标记。
    public static let knownEventTypes: Set<String> = [
        "turn/start", "turn/end", "step/start", "step/end",
        "user/message", "developer/message", "system/message",
        "assistant/message", "assistant/attempt",
        "tool/call", "tool/result",
        "request/header", "request/context",
        "session/end-seed", "agent/inbox/spliced",
        "compaction/start", "compaction/summary", "compaction/end",
    ]

    /// 产消息、可进有序 surface 的五种类型(types.ts:440-445)。只有这些类型可带 SurfaceOp。
    public static let surfaceEventTypes: Set<String> = [
        "system/message", "developer/message", "user/message", "assistant/message", "tool/result",
    ]

    /// 模型可见效果需要显式纯解释器的类型(DSH `MESSAGE_PROJECTION_EVENT_TYPES`,核心只有
    /// image/offload,Vela 不搬;留空集保住机制)。
    public static let messageProjectionEventTypes: Set<String> = []

    /// 类型是否可进 surface(DSH `isSurfaceEligibleType`)。
    public static func isSurfaceEligibleType(_ type: String) -> Bool {
        surfaceEventTypes.contains(type)
    }

    /// 一条已提交事件按 DSH `pluginRecordOf` 的读法:是开放口子的事件才返回记录。
    public var pluginRecord: PluginRecord? {
        if case .plugin(let record) = self { return record }
        return nil
    }
}

// MARK: - 事件信封

/// 会话日志里的一条不可变条目(DSH `SessionEvent`)。信封字段:type(计算属性)、seq、time、
/// data、ignorable、surfaceOp、sourceEventSeqs;可选字段缺省不写键。
/// DSH 靠 type 的判别联合收窄 data;Swift 里 switch event.data 即可,`type` 只用于落盘
/// 与比较。
public struct SessionEvent: Sendable, Equatable {
    /// 日志内的单调序号;等于入日志时的日志长度(连续性契约,session-store/index.ts:352-354)。
    public let seq: SessionSeq
    /// 追加那一刻的 Unix 毫秒(session-store/index.ts:198-201)。
    public let time: Int64
    /// 载荷,强类型的枚举。
    public let data: SessionEventData
    /// 标记读者遇到不认识的类型时可以安全跳过。缺省(required):不认识又没标记必须拒绝重建
    /// (types.ts:507-517)。写侧只对纯记录(开放口子)置 true。
    public let ignorable: Bool?
    /// surface 位置:产消息的事件必须有,其余事件不许有(未知但可忽略的记录除外)。
    public let surfaceOp: SurfaceOp?
    /// 本事件由哪些更早事件派生而来;完整、唯一、非空、都早于本事件;assistant/message 禁带。
    public let sourceEventSeqs: [SessionSeq]?

    /// 事件类型字符串(与 DSH 逐字相同)。
    public var type: String { data.type }

    init(seq: SessionSeq,
         time: Int64,
         data: SessionEventData,
         ignorable: Bool? = nil,
         surfaceOp: SurfaceOp? = nil,
         sourceEventSeqs: [SessionSeq]? = nil) {
        self.seq = seq
        self.time = time
        self.data = data
        // 开放口子的事件一律 ignorable(DSH #appendRecord 在构造处写死,session-store/index.ts:445-454);
        // 其余事件尊重传入值(append 只传 nil,解码路径不经过这里)。
        if case .plugin = data {
            self.ignorable = true
        } else {
            self.ignorable = ignorable
        }
        self.surfaceOp = surfaceOp
        self.sourceEventSeqs = sourceEventSeqs
    }

    fileprivate enum CodingKeys: String, CodingKey {
        case type, seq, time, data, ignorable, surfaceOp, sourceEventSeqs
    }

    /// 把 JSON 数字收成序号:必须是整数且非负、非负零(DSH isEventSeq,surface.ts:263-269)。
    /// 用 `Int(exactly:)` 收:放不进 Int 的数字(比如 2^63)得到 nil、走抛错,而不是 `Int(n)` 当场 trap——
    /// 这条在读文件的路径上,落盘的字节不能有让进程崩掉的力量。
    static func seqValue(_ value: JSONValue?, context: String) throws -> SessionSeq {
        guard case .number(let n) = value,
              let integer = Int(exactly: n), integer >= 0,
              !(n == 0 && n.sign == .minus) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: [], debugDescription: "\(context) must be a non-negative integer, got \(String(describing: value))"))
        }
        return try SessionSeq(integer)
    }
}

extension SessionEvent: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        // 信封只认这七个键(DSH validation.ts:100-113 的键白名单):多出来的键拒绝重建——
        // 可忽略标记只管不认识的事件类型,不管信封上的别的变化。
        guard case .object(let envelope) = try JSONValue(from: decoder),
              envelope.keys.allSatisfy({ CodingKeys(rawValue: $0) != nil }) else {
            throw DecodingError.dataCorruptedError(forKey: .type, in: container,
                                                   debugDescription: "invalid event envelope")
        }
        let rawSeq = try container.decode(Int.self, forKey: .seq)
        guard let seq = try? SessionSeq(rawSeq) else {
            throw DecodingError.dataCorruptedError(forKey: .seq, in: container,
                                                   debugDescription: "seq must be a non-negative integer, got \(rawSeq)")
        }
        let time = try container.decode(Int64.self, forKey: .time)
        if let ignorable = try container.decodeIfPresent(Bool.self, forKey: .ignorable) {
            // 信封只认 true(DSH validation.ts:121:present 且不是 true 就抛)。
            guard ignorable else {
                throw DecodingError.dataCorruptedError(forKey: .ignorable, in: container,
                                                       debugDescription: "ignorable must be true when present")
            }
            self.ignorable = ignorable
        } else {
            self.ignorable = nil
        }
        if let rawOp = try container.decodeIfPresent(JSONValue.self, forKey: .surfaceOp) {
            self.surfaceOp = try SurfaceOp(validating: rawOp, eventType: type)
        } else {
            self.surfaceOp = nil
        }
        if let rawSeqs = try container.decodeIfPresent([JSONValue].self, forKey: .sourceEventSeqs) {
            self.sourceEventSeqs = try rawSeqs.map { try Self.seqValue($0, context: "sourceEventSeqs") }
        } else {
            self.sourceEventSeqs = nil
        }
        self.data = try SessionEventData.decodePayload(type: type, container: container, ignorable: ignorable)
        self.seq = seq
        self.time = time
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(seq.value, forKey: .seq)
        try container.encode(time, forKey: .time)
        // 载荷直接写进信封容器;不经过 data.encode(to:)——那会把 type/data 再包一层。
        try data.encodePayload(to: &container)
        try container.encodeIfPresent(ignorable, forKey: .ignorable)
        try container.encodeIfPresent(surfaceOp, forKey: .surfaceOp)
        try container.encodeIfPresent(sourceEventSeqs, forKey: .sourceEventSeqs)
    }
}

// MARK: - 载荷的编解码分派

extension SessionEventData: Codable {
    /// 按类型字符串解出载荷。不认识的类型:带可忽略标记的解成 `.plugin`(保 seq 连续),
    /// 没标记的拒绝重建(DSH docs/subsystems/session.zh.md:273-283)。
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: SessionEvent.CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        let ignorable = try container.decodeIfPresent(Bool.self, forKey: .ignorable)
        self = try Self.decodePayload(type: type, container: container, ignorable: ignorable)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: SessionEvent.CodingKeys.self)
        try container.encode(type, forKey: .type)
        try encodePayload(to: &container)
    }

    /// 只编载荷部分,不写 type 键。信封(SessionEvent)直接调它,避免把 data 再包一层
    /// {"type","data"} 的嵌套;线上形状是顶层一个 type、data 就是载荷本身。
    fileprivate func encodePayload(to container: inout KeyedEncodingContainer<SessionEvent.CodingKeys>) throws {
        switch self {
        case .turnStart(let d): try container.encode(d, forKey: .data)
        case .turnEnd(let d): try container.encode(d, forKey: .data)
        case .stepStart(let d): try container.encode(d, forKey: .data)
        case .stepEnd(let d): try container.encode(d, forKey: .data)
        case .userMessage(let d): try container.encode(d, forKey: .data)
        case .developerMessage(let d): try container.encode(d, forKey: .data)
        case .systemMessage(let d): try container.encode(d, forKey: .data)
        case .assistantMessage(let d): try container.encode(d, forKey: .data)
        case .assistantAttempt(let d): try container.encode(d, forKey: .data)
        case .toolCall(let d): try container.encode(d, forKey: .data)
        case .toolResult(let d): try container.encode(d, forKey: .data)
        case .requestHeader(let d): try container.encode(d, forKey: .data)
        case .requestContext(let d): try container.encode(d, forKey: .data)
        case .sessionEndSeed(let d): try container.encode(d, forKey: .data)
        case .agentInboxSpliced(let d): try container.encode(d, forKey: .data)
        case .compactionStart(let d): try container.encode(d, forKey: .data)
        case .compactionSummary(let d): try container.encode(d, forKey: .data)
        case .compactionEnd(let d): try container.encode(d, forKey: .data)
        case .plugin(let record): try container.encode(record.data, forKey: .data)
        }
    }

    fileprivate static func decodePayload(type: String,
                                          container: KeyedDecodingContainer<SessionEvent.CodingKeys>,
                                          ignorable: Bool?) throws -> SessionEventData {
        switch type {
        case "turn/start": return .turnStart(try container.decode(TurnStartData.self, forKey: .data))
        case "turn/end": return .turnEnd(try container.decode(TurnEndData.self, forKey: .data))
        case "step/start": return .stepStart(try container.decode(StepStartData.self, forKey: .data))
        case "step/end": return .stepEnd(try container.decode(StepEndData.self, forKey: .data))
        case "user/message": return .userMessage(try container.decode(UserMessage.self, forKey: .data))
        case "developer/message": return .developerMessage(try container.decode(DeveloperMessageData.self, forKey: .data))
        case "system/message": return .systemMessage(try container.decode(SystemMessageData.self, forKey: .data))
        case "assistant/message": return .assistantMessage(try container.decode(AssistantMessageData.self, forKey: .data))
        case "assistant/attempt": return .assistantAttempt(try container.decode(AssistantAttemptData.self, forKey: .data))
        case "tool/call": return .toolCall(try container.decode(ToolCallData.self, forKey: .data))
        case "tool/result": return .toolResult(try container.decode(ToolResultData.self, forKey: .data))
        case "request/header": return .requestHeader(try container.decode(RequestHeaderData.self, forKey: .data))
        case "request/context": return .requestContext(try container.decode(RequestContext.self, forKey: .data))
        case "session/end-seed": return .sessionEndSeed(try container.decode(SessionEndSeedData.self, forKey: .data))
        case "agent/inbox/spliced": return .agentInboxSpliced(try container.decode(InboxSplice.self, forKey: .data))
        case "compaction/start": return .compactionStart(try container.decode(CompactionStartData.self, forKey: .data))
        case "compaction/summary": return .compactionSummary(try container.decode(CompactionSummaryData.self, forKey: .data))
        case "compaction/end": return .compactionEnd(try container.decode(CompactionEndData.self, forKey: .data))
        default:
            if ignorable == true {
                return .plugin(PluginRecord(type: type, data: try container.decode(JSONValue.self, forKey: .data)))
            }
            throw SessionError.unknownEventType(
                "session event type \"\(type)\" is not known to this build and is not marked ignorable; refusing to reconstruct")
        }
    }
}

// MARK: - 无损 JSON 校验

extension JSONValue {
    /// JSONValue 域里唯一的非法数字是非有限数与负零(DSH snapshotJsonValue 的拒绝清单)。
    var isLosslessJSON: Bool {
        switch self {
        case .null, .bool, .string: return true
        case .number(let n): return n.isFinite && !(n == 0 && n.sign == .minus)
        case .array(let items): return items.allSatisfy(\.isLosslessJSON)
        case .object(let dict): return dict.values.allSatisfy(\.isLosslessJSON)
        }
    }
}

extension SessionEventData {
    /// 载荷的无损 JSON 校验。强类型把「能转 JSON」这一条兜住大半,运行时只剩两处:
    /// Double 必须有限(温度),JSONValue 里不能有非有限数或负零(DSH session-store/index.ts:178-195)。
    func validateLosslessJSON(subject: String) throws {
        func requireFinite(_ n: Double) throws {
            guard n.isFinite && !(n == 0 && n.sign == .minus) else {
                throw SessionError.notSerializableData("\(subject) carries non-JSON-serializable data")
            }
        }
        func requireLossless(_ value: JSONValue) throws {
            guard value.isLosslessJSON else {
                throw SessionError.notSerializableData("\(subject) carries non-JSON-serializable data")
            }
        }
        switch self {
        case .requestHeader(let d):
            if let temperature = d.header.config.temperature { try requireFinite(temperature) }
            for tool in d.header.tools ?? [] { try requireLossless(tool.parameters) }
        case .assistantMessage(let d):
            if let replayState = d.message.source.replayState { try requireLossless(replayState) }
            for record in d.stream {
                if case .chunk(_, let chunk) = record { try requireLossless(chunk) }
            }
        case .assistantAttempt(let d):
            for record in d.stream {
                if case .chunk(_, let chunk) = record { try requireLossless(chunk) }
            }
        case .toolResult(let d):
            if let meta = d.meta { try requireLossless(meta) }
        case .plugin(let record):
            // Vela 不搬 DSH 的 `plugin:` 语法,类型名走自己的词表(ADR-0033 5.3),但三条值域照拒:
            // 空类型名;没有 `<命名空间>/<名字>` 的形状;与本构建认识的类型同名——同名的记录写进文件
            // 再读回来会按那个类型解载荷,必坏。
            if record.type.isEmpty {
                throw SessionError.invalidPayload("\(subject) plugin record requires a nonempty type")
            }
            if SessionEventData.knownEventTypes.contains(record.type) || !Self.hasNamespace(record.type) {
                throw SessionError.invalidPayload(
                    "\(subject) plugin record type \"\(record.type)\" must be \"<namespace>/<name>\" and must not reuse a known event type")
            }
            try requireLossless(record.data)
        default:
            break
        }
    }

    /// 类型名是不是 `<命名空间>/<名字>`:第一个斜杠前后都非空(斜杠可以不止一个,如 `agent/inbox/spliced`)。
    private static func hasNamespace(_ type: String) -> Bool {
        guard let slash = type.firstIndex(of: "/") else { return false }
        return type[..<slash].isEmpty == false && type.index(after: slash) < type.endIndex
    }
}
