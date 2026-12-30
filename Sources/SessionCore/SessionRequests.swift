import Foundation

// 请求侧的词表与折叠:对应 DSH llm/llm/src/types.ts:51-72(LlmFailure)、:182-196(TokenUsage)、
// :443-451(SystemPromptUpdate)、:517-528(ToolSchema)、:541-552(ToolHistory),
// llm/llm/src/call-config.ts(LlmCallConfig、LlmCallConfigAdapterDefaults),
// core/session/src/types.ts:242-275(EpochHeader、RequestContext、RequestHeaderReason),
// core/session/src/request-header.ts(canonicalHeader、headerEquals、foldRequestHeader)
// 与 core/session/src/tool-history.ts(ToolHistoryProjection)。

/// 一次模型调用的记账(DSH `TokenUsage`)。计数互不相交:inputTokens 只是不带缓存的输入;
/// 命中缓存的输入单独记在 cacheRead/cacheWrite(计费输入 = 三者之和)。
public struct TokenUsage: Sendable, Equatable, Codable {
    public var inputTokens: Int
    public var outputTokens: Int
    /// 全调用精确总数(含聚合输入与输出);拿不到或不一致时缺省。
    public var totalTokens: Int?
    public var cacheReadTokens: Int?
    public var cacheWriteTokens: Int?
    public var reasoningTokens: Int?

    public init(inputTokens: Int,
                outputTokens: Int,
                totalTokens: Int? = nil,
                cacheReadTokens: Int? = nil,
                cacheWriteTokens: Int? = nil,
                reasoningTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
    }
}

/// 提供方或传输失败的可序列化事实;是否可重试由策略决定(DSH `LlmFailure`)。
public struct LlmFailure: Sendable, Equatable, Codable {
    /// 人能读的失败描述。
    public var message: String
    /// 稳定的、与提供方无关的机器路由码。
    public var code: String
    /// 提供方返回的 HTTP 状态,有则给。
    public var status: Int?
    /// 提供方要求推迟的毫秒数,有效且拿到时才给。
    public var providerRetryAfterMs: Int?
    /// 提供方发的请求标识,诊断用。
    public var requestId: String?

    public init(message: String, code: String, status: Int? = nil, providerRetryAfterMs: Int? = nil, requestId: String? = nil) {
        self.message = message
        self.code = code
        self.status = status
        self.providerRetryAfterMs = providerRetryAfterMs
        self.requestId = requestId
    }
}

/// 工具的 JSON Schema 描述,发给模型的那份(DSH `ToolSchema`)。
public struct ToolSchema: Sendable, Equatable, Codable {
    /// 请求把工具定义延迟加载进模型上下文(Anthropic 的 defer_loading 说法)。
    public var deferLoading: Bool?
    public var name: String
    public var description: String
    /// 参数的 JSON Schema 对象。
    public var parameters: JSONValue

    public init(name: String, description: String, parameters: JSONValue, deferLoading: Bool? = nil) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.deferLoading = deferLoading
    }
}

/// 具体的生成设置;省略的项用所选路由的默认(DSH `LlmCallControls`)。
/// 温度是唯一的 Double:追加时校验有限且非负零,其余都是整数或字符串。
public struct LlmCallConfig: Sendable, Equatable, Codable {
    /// 注册的提供方路由。
    public var provider: String
    public var model: String
    /// 适配器拥有的推理档位,缺省走提供方/默认行为。
    public var reasoningEffort: String?
    public var temperature: Double?
    public var maxTokens: Int?
    public var stop: [String]?

    public init(provider: String,
                model: String,
                reasoningEffort: String? = nil,
                temperature: Double? = nil,
                maxTokens: Int? = nil,
                stop: [String]? = nil) {
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.stop = stop
    }
}

/// 由精确适配器解析出来、而不是调用方提议的有效配置字段(DSH `LlmCallConfigAdapterDefaults`)。
/// 标记只有 true 一种取值;两个都缺省时整个对象按规范省略。
public struct LlmCallConfigAdapterDefaults: Sendable, Equatable, Codable {
    public var reasoningEffort: Bool?
    public var maxTokens: Bool?

    /// 两个标记都没有就是「空」,request/header 的校验会拒绝(DSH `must omit empty adapterDefaults`)。
    public var isEmpty: Bool { reasoningEffort != true && maxTokens != true }

    public init(reasoningEffort: Bool? = nil, maxTokens: Bool? = nil) {
        self.reasoningEffort = reasoningEffort
        self.maxTokens = maxTokens
    }
}

/// 派生历史之外记录的请求状态:调用配置与工具(DSH `EpochHeader`)。
/// 系统提示词不属于请求头——它是派生历史,即 system/message 的节点。
/// 最新的完整 `request/header` 快照重建请求头;规范的空可选字段一律省略。
public struct EpochHeader: Sendable, Equatable, Codable {
    /// 这场对话的调用配置(提供方、模型、推理档位、采样标量)。
    public var config: LlmCallConfig
    /// 从确切适配器物化出来的有效配置字段。
    public var adapterDefaults: LlmCallConfigAdapterDefaults?
    /// 已组装的工具 schema;没有工具的请求缺省。
    public var tools: [ToolSchema]?

    public init(config: LlmCallConfig, adapterDefaults: LlmCallConfigAdapterDefaults? = nil, tools: [ToolSchema]? = nil) {
        self.config = config
        self.adapterDefaults = adapterDefaults
        self.tools = tools
    }
}

/// 为什么追加一条 `request/header` 快照(DSH `RequestHeaderReason`)。
/// `initial`:日志的第一条头(新对话);`resume`:循环实例对已有头的第一笔请求;
/// `change`:后面的请求用了不同的头;`series`:未变的头显式开启一条新消息序列,或跟在
/// surface 替换之后。其他原因带 `startsSeries` 表示同时开启了新序列。
public enum RequestHeaderReason: String, Sendable, Codable, Equatable {
    case initial
    case resume
    case change
    case series
}

/// 模型是否接受历史内的原生 system 更新(DSH `SystemPromptUpdate`)。
/// `in-history`:后到的 system 消息按追加或显式取代通知读。
public enum SystemPromptUpdate: String, Sendable, Codable, Equatable {
    case inHistory = "in-history"
}

/// 一次已解析模型路由的注册期元数据(DSH `RequestContext`)。
/// 只在路由、容量或 system 更新模式变化时记录;不参与请求重建、头的相等比较或系统段接纳。
public struct RequestContext: Sendable, Equatable, Codable {
    /// 元数据所属的注册提供方路由。
    public var provider: String
    /// 元数据所属的提供方模型 id。
    public var model: String
    /// 请求加响应合计的上下文上限(以 token 计),有公布才给。
    public var contextWindow: Int?
    /// 路由把任意位置最新一条 system 消息当有效系统提示词时是 in-history。
    public var systemPromptUpdate: SystemPromptUpdate?

    public init(provider: String, model: String, contextWindow: Int? = nil, systemPromptUpdate: SystemPromptUpdate? = nil) {
        self.provider = provider
        self.model = model
        self.contextWindow = contextWindow
        self.systemPromptUpdate = systemPromptUpdate
    }
}

/// 自上次声明重置以来的工具声明与更新身份(DSH `ToolHistory`)。
public struct ToolHistory: Sendable, Equatable, Codable {
    /// 这段历史开始时的完整有效声明。
    public var tools: [ToolSchema]
    /// 按顺序的 developer 消息;新增的定义从各自引用的历史头里解析出来。
    public var updates: [Update]

    public struct Update: Sendable, Equatable, Codable {
        /// 在派生请求历史里定位这条更新用的身份。
        public var messageId: MessageId
        /// 从事件引用的请求头解析出来的新增定义。
        public var additions: [ToolSchema]

        public init(messageId: MessageId, additions: [ToolSchema]) {
            self.messageId = messageId
            self.additions = additions
        }
    }

    public init(tools: [ToolSchema], updates: [Update]) {
        self.tools = tools
        self.updates = updates
    }
}

// MARK: - 请求头折叠(request-header.ts)

/// 把头规范成唯一形式:空工具表变成省略的字段,与请求的组装方式一致;记录、折叠与比较
/// 都用这一个表示(DSH `canonicalHeader`)。adapterDefaults 只在带 true 标记时保留。
public func canonicalHeader(_ header: EpochHeader) -> EpochHeader {
    let defaults = header.adapterDefaults
    let keepDefaults = defaults?.reasoningEffort == true || defaults?.maxTokens == true
    return EpochHeader(
        config: header.config,
        adapterDefaults: keepDefaults ? defaults : nil,
        tools: (header.tools?.isEmpty == false) ? header.tools : nil,
    )
}

/// 规范头之间的逐字段相等;工具 schema 按顺序比较(DSH `headerEquals`)。
public func headerEquals(_ a: EpochHeader, _ b: EpochHeader) -> Bool {
    if a.config != b.config { return false }
    if a.adapterDefaults?.reasoningEffort != b.adapterDefaults?.reasoningEffort { return false }
    if a.adapterDefaults?.maxTokens != b.adapterDefaults?.maxTokens { return false }
    let at = a.tools ?? []
    let bt = b.tools ?? []
    return at == bt
}

/// 把一段日志(或任意前缀)的头事件折成最后一条快照之后生效的 `EpochHeader`;
/// 非头事件跳过。这是离线重建路径,活会话用同样的折叠做增量(DSH `foldRequestHeader`)。
public func foldRequestHeader(_ events: [SessionEvent], from state: EpochHeader? = nil) -> EpochHeader? {
    var result = state
    for event in events {
        if case .requestHeader(let data) = event.data {
            result = canonicalHeader(data.header)
        }
    }
    return result
}

// MARK: - 工具历史折叠(tool-history.ts)

/// 按提交顺序把头事件与 developer 消息独立于模型能力地折起来
/// (DSH `ToolHistoryProjection`,core/session/src/tool-history.ts)。
/// 持有的是待定身份的声明表,不是事件历史;只在持锁的折叠路径上用。
final class ToolHistoryProjection: @unchecked Sendable {
    /// 各请求头序号对应的工具声明,供 tool-addition 引用。
    private var headers: [SessionSeq: [ToolSchema]] = [:]
    /// 当前声明系列里保留下来的定义,含已移除的工具。
    private var declared: [String: ToolSchema] = [:]
    /// 最新请求头里的有效定义。
    private var active: [ToolSchema] = []
    /// 从基线与记录的更新重建的有效名字。
    private var available: Set<String> = []
    /// 开始当前声明系列的头;第一条头之前缺省。
    private var baselineSeq: SessionSeq?
    /// 当前基线与已解析更新的不可变请求快照。
    private var history = ToolHistory(tools: [], updates: [])

    /// 消费下一条已提交事件(日志顺序;恢复时含继承的事件)。
    /// // DSH core/session-store/src/tool-history.ts:195-240
    func apply(_ event: SessionEvent) throws {
        switch event.data {
        case .requestHeader(let data):
            let tools = data.header.tools ?? []
            headers[event.seq] = tools
            // 保留下来的名字不能悄悄换成别的定义,否则前缀复用失效;恢复时没变的名字
            // 由它记录的新增重新给回。
            let redeclared = tools.contains { tool in
                declared[tool.name].map { $0 != tool } ?? false
            }
            if baselineSeq == nil || data.reason == .series || data.startsSeries == true || redeclared {
                baselineSeq = event.seq
                var fresh: [String: ToolSchema] = [:]
                for tool in tools { fresh[tool.name] = tool }
                declared = fresh
                history = ToolHistory(tools: tools, updates: [])
                available = Set(tools.map(\.name))
            }
            active = tools
        case .developerMessage(let data):
            let definitions = data.headerSeq.flatMap { headers[$0] }
            var additions: [ToolSchema] = []
            for block in data.message.content {
                if case .toolAddition(let addition) = block {
                    guard let tool = definitions?.first(where: { $0.name == addition.toolName }) else {
                        throw SessionError.invalidPayload("tool history: missing definition for \(addition.toolName)")
                    }
                    additions.append(tool)
                }
            }
            for tool in additions { declared[tool.name] = tool }
            for block in data.message.content {
                switch block {
                case .toolAddition(let addition): available.insert(addition.toolName)
                case .toolRemoval(let removal): available.remove(removal.toolName)
                default: break
                }
            }
            history = ToolHistory(tools: history.tools, updates: history.updates + [
                ToolHistory.Update(messageId: data.message.id, additions: additions),
            ])
        default:
            break
        }
    }

    /// 读一份不可变快照;后续事件不会改动它。
    /// 工具更新出现之前的会话,头没有配套的更新,此时按「完整声明、无更新」给。
    /// // DSH core/session-store/src/tool-history.ts:322
    func snapshot() -> ToolHistory {
        if active.count != available.count || active.contains(where: { !available.contains($0.name) }) {
            return ToolHistory(tools: active, updates: [])
        }
        return history
    }
}
