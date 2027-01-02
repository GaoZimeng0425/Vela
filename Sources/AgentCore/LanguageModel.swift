import Foundation

/// 一次模型请求(中立形态;各 provider 客户端负责翻译成线上协议)。
public struct ModelRequest: Sendable, Equatable {
    public let system: String
    public let items: [ConversationItem]
    public let tools: [ToolSpec]
    /// 每轮刷新的运行时状态(状态块 <vela:ctx>;nil = 无)。渲染在请求**尾部**而非 system 里:
    /// 供应商前缀缓存(GLM 隐式自动)按公共前缀匹配,易变内容放 system 会打断
    /// 整个对话体的前缀命中;system/历史保持稳定,新鲜内容(观察+状态)沉到尾部。
    public let runtimeContext: String?
    /// 控制项(ADR-0028):「请求发出前」的挂钩给的;一项都没动 = 照客户端自己的设置
    public let controls: RequestControls
    /// 哪一场会话发的(nil = 不属于会话)。服务端据此把同一场的请求分给同一台机器,前缀缓存才接得上(ADR-0026 第 23 节)
    public let sessionID: String?

    public init(system: String, items: [ConversationItem], tools: [ToolSpec] = [], runtimeContext: String? = nil,
                controls: RequestControls = RequestControls(), sessionID: String? = nil) {
        self.system = system
        self.items = items
        self.tools = tools
        self.runtimeContext = runtimeContext
        self.controls = controls
        self.sessionID = sessionID
    }
}

/// 流式事件:零到多个文本增量,最后恰好一个 `done`。
/// 回复的结束原因(接口的 `finish_reason` 整理成中立形态)。
/// `length` 是输出被截断(ADR-0026 4.2):截断的工具调用不能拿去执行
public enum ModelFinishReason: Sendable, Equatable, Codable {
    /// 正常结束
    case stop
    /// 输出到了上限,回复被截断
    case length
    /// 停在工具调用上
    case toolCalls
    /// 被内容过滤拦下
    case contentFilter
    /// 被模型安全策略拦截(智谱)
    case sensitive
    /// 推理中途断开(智谱)
    case networkError
    /// 认不得的写法,原样留着
    case unknown(String)

    public init(wire: String) {
        switch wire {
        case "stop": self = .stop
        case "length": self = .length
        case "tool_calls", "function_call": self = .toolCalls
        case "content_filter": self = .contentFilter
        case "sensitive": self = .sensitive
        case "network_error": self = .networkError
        default: self = .unknown(wire)
        }
    }
}

/// 流式事件:零到多个文字增量;接口回报了的话,结束之前各有一次结束原因与用量(先结束原因);最后恰好一个 `done`。
/// 出错的流没有 `done`(以抛错结束)
public enum ModelEvent: Sendable, Equatable {
    case textDelta(String)
    /// 接口回报的用量(ADR-0026 第 3 节):流式在最后一个数据块;中断时可能收不到
    case usage(TokenUsage)
    /// 结束原因(ADR-0026 4.2):`length` = 输出被截断。在结束事件之前
    case finished(ModelFinishReason)
    case done(AssistantMessage)
}

/// 语言模型适配器(ADR-0001:换 provider/模型 = 换一个实现)。
public protocol LanguageModel: Sendable {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error>
}

/// 模型接口拒收:请求超出模型的上下文窗口(各 provider 客户端按自己的错误码/文案识别后抛它)。
/// 循环收到后强制压缩一次再重发(ADR-0024 4.8 第 3 条),仍超长才按模型出错收尾。
public struct ContextWindowExceeded: Error, Sendable, Equatable, LocalizedError, ModelFailureCarrying {
    /// 端点原话(截短后给人看)
    public let detail: String

    public init(detail: String) {
        self.detail = detail
    }

    /// 上下文超长不算请求出错:走强制压缩后重发(ADR-0026 4.1)
    public var modelFailure: ModelFailure { ModelFailure(kind: .overflow) }

    public var errorDescription: String? {
        "上下文超长:" + String(detail.prefix(120)).replacingOccurrences(of: "\n", with: " ")
    }
}

/// 模型流没有给出 `done` 就结束了。
public struct ModelStreamIncomplete: Error, Sendable, Equatable, ModelFailureCarrying {
    public init() {}

    /// 吐了字之后断流算值得重试那一类(ADR-0026 4.1)
    public var modelFailure: ModelFailure { ModelFailure(kind: .streamBroke) }
}

extension LanguageModel {
    /// 非流式便捷:收集到 `done` 为止。
    public func complete(_ request: ModelRequest) async throws -> AssistantMessage {
        try await completeWithUsage(request).message
    }

    /// 同上,连接口回报的用量一起;没回报为 nil
    public func completeWithUsage(_ request: ModelRequest) async throws -> (message: AssistantMessage, usage: TokenUsage?) {
        var usage: TokenUsage?
        for try await event in stream(request) {
            switch event {
            case .usage(let reported): usage = reported
            case .done(let message): return (message, usage)
            case .textDelta, .finished: break
            }
        }
        try Task.checkCancellation() // 取消时流静默结束,如实报取消
        throw ModelStreamIncomplete()
    }
}
