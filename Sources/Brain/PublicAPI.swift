import Foundation

/// 上下文包 v0(M2 spike;完整版见 ADR-0001 上下文包:选中文本/光标/环境元数据逐步补)。
/// 每轮决策前重采——工具执行后屏幕已变,上一轮的图不可复用(CONTEXT.md 语义)。
public struct ContextPack: Sendable, Equatable {
    /// 前台应用名(如 "微信")
    public let frontmostApp: String
    /// 前台应用 bundle id(GateKeeper 终端规则用;读不到为空)
    public let frontmostBundleID: String
    /// 前台窗口标题(读不到为空)
    public let windowTitle: String
    /// 整屏截图(JPEG 字节;nil = 无截图权限或采集失败,大脑降级为纯文本决策)
    public let screenshotJPEG: Data?
    /// 采集时间(unix 秒)
    public let capturedAt: TimeInterval

    public init(
        frontmostApp: String,
        frontmostBundleID: String = "",
        windowTitle: String = "",
        screenshotJPEG: Data? = nil,
        capturedAt: TimeInterval = 0
    ) {
        self.frontmostApp = frontmostApp
        self.frontmostBundleID = frontmostBundleID
        self.windowTitle = windowTitle
        self.screenshotJPEG = screenshotJPEG
        self.capturedAt = capturedAt
    }
}

/// 大脑决策(原生 tool-use 的 Swift 投影)。
/// `tool == nil` = 收口回复(只播报 `say` 不执行任何动作)。
public struct AgentDecision: Sendable, Equatable {
    /// 给用户的播报文案(一句人话)
    public let say: String
    /// 要执行的工具名(nil = 收口)
    public let tool: String?
    /// 工具参数(值统一为字符串,工具自行解析)
    public let args: [String: String]
    /// 原生 tool-use 的调用 id(多轮回放 assistant.tool_calls 时必须原样带回;
    /// JSON 降级路径/单测可为 nil)
    public let callID: String?

    public init(say: String, tool: String? = nil, args: [String: String] = [:], callID: String? = nil) {
        self.say = say
        self.tool = tool
        self.args = args
        self.callID = callID
    }

    /// 纯对话决策(无动作)
    public static func talk(_ say: String) -> AgentDecision {
        AgentDecision(say: say)
    }
}

/// 大脑可见的工具说明(原生 tool-use 的 tools 数组原料;组装层从 ToolRegistry 映射)。
public struct ToolSpec: Sendable, Equatable {
    public let name: String
    public let description: String
    public let parameters: [Parameter]

    public struct Parameter: Sendable, Equatable {
        /// "string" | "number"
        public let type: String
        public let name: String
        public let description: String
        public let required: Bool

        public init(type: String, name: String, description: String, required: Bool) {
            self.type = type
            self.name = name
            self.description = description
            self.required = required
        }
    }

    public init(name: String, description: String, parameters: [Parameter]) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

/// 大脑抽象(ADR-0001 铁律:能力 = 协议 + 可替换实现)。
/// 真实现 `GLMThinking`(直连 GLM API,ADR-0004 LLM 原生回路);单测注入假实现。
///
/// 多步契约(M2 迭代):AgentFlow 维护 `turns`(已发生的决策与工具结果),
/// 每轮带着完整历史 + **新鲜上下文包**(工具执行后屏幕已变,ADR-0010)来问;
/// 返回 `tool == nil` 即任务收口(整段 loop 结束,`say` 为总结播报)。
public protocol Thinking: Sendable {
    /// 依据用户话语 + 历史轮次 + 本轮上下文做决策。
    /// - Parameters:
    ///   - transcript: 用户原话(每轮都带,大脑锚点)
    ///   - turns: 已发生的轮次(决策 + 工具结果),第一轮为空
    ///   - context: 本轮新鲜上下文包
    /// - Throws: `ThinkingError`
    func decide(transcript: String, turns: [AgentTurn], context: ContextPack) async throws -> AgentDecision
}

/// 一轮已发生的交互(多步 loop 的历史单元)。
public enum AgentTurn: Sendable, Equatable {
    /// 大脑本做出的决策(assistant)
    case decision(AgentDecision)
    /// 该决策的工具执行结果(原生 tool-use 的 tool 角色消息;callID 配对用)
    case toolResult(tool: String, ok: Bool, detail: String, callID: String? = nil)

    /// 便捷:纯历史摘要(诊断/测试断言用)
    public var summary: String {
        switch self {
        case .decision(let d):
            return "decision(\(d.tool ?? "nil"):\(d.say.prefix(30)))"
        case .toolResult(let tool, let ok, let detail, _):
            return "result(\(tool) \(ok ? "ok" : "fail"):\(detail.prefix(40)))"
        }
    }
}

/// Brain 模块错误。description 面向用户可读(面板直接展示)。
public enum ThinkingError: Error, Sendable, CustomStringConvertible, LocalizedError {
    /// 没配 API key(env ZAI_API_KEY 或 ~/.zshrc 里的 export 都没有)
    case noAPIKey
    /// 网络/HTTP 层失败
    case transportFailed(String)
    /// API 返回了非 200
    case http(Int, String)
    /// 响应体解析失败(非 JSON / 结构不符)
    case badResponse(String)

    public var description: String {
        switch self {
        case .noAPIKey:
            return "未配置 GLM API Key(需要环境变量 ZAI_API_KEY,或在 ~/.zshrc 里 export)"
        case .transportFailed(let why):
            return "连接 GLM 失败:\(why)"
        case .http(let code, let body):
            let brief = String(body.prefix(120)).replacingOccurrences(of: "\n", with: " ")
            return "GLM 返回 HTTP \(code):\(brief)"
        case .badResponse(let why):
            return "GLM 响应无法解析:\(why)"
        }
    }

    public var errorDescription: String? { description }
}
