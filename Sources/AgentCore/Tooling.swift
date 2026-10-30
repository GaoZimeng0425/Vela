import Foundation

// MARK: - 工具目录(大脑可见的 schema)

/// 工具参数声明(原生 tool-use JSON Schema 的投影)。
public struct ToolParam: Sendable, Equatable {
    /// "string" | "number"
    public let type: String
    public let name: String
    public let description: String
    public let required: Bool

    public init(type: String, name: String, description: String, required: Bool = true) {
        self.type = type
        self.name = name
        self.description = description
        self.required = required
    }
}

/// 一个工具的对外说明(LLM 客户端据此生成 tools 数组)。
public struct ToolSpec: Sendable, Equatable {
    public let name: String
    public let description: String
    public let parameters: [ToolParam]

    public init(name: String, description: String, parameters: [ToolParam]) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

// MARK: - 调用与结果

/// 模型发起的一次工具调用(原生 tool-use 的中立投影;id 回放时必须原样带回)。
public struct ToolCall: Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    /// 参数对象(非法 JSON 由客户端降级为空对象,工具按缺参报错)
    public let arguments: JSONValue

    public init(id: String, name: String, arguments: JSONValue = .object([:])) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    /// 便捷构造(测试/本地合成调用):全部参数按字符串。
    public init(id: String = "", name: String, args: [String: String]) {
        self.init(id: id, name: name, arguments: .object(args.mapValues { .string($0) }))
    }

    /// 字符串参数(数字也转文本)。
    public func string(_ key: String) -> String? { arguments[key]?.stringValue }

    /// 数字参数(字符串里的数字也认)。
    public func number(_ key: String) -> Double? { arguments[key]?.doubleValue }

    /// 面板展示用:参数值按键序拼接。
    public var argumentSummary: String {
        guard case .object(let object) = arguments else { return "" }
        return object.sorted { $0.key < $1.key }.compactMap { $0.value.stringValue }.joined(separator: " ")
    }
}

/// 工具执行结果(detail 纯文本,回喂大脑 + 面板展示)。
public struct ToolResult: Sendable, Equatable, Codable {
    public let ok: Bool
    public let detail: String
    /// 工具看过的截图(look;JPEG)。只进会话记录(ADR-0020),不回喂模型
    public let image: Data?

    public init(ok: Bool, detail: String, image: Data? = nil) {
        self.ok = ok
        self.detail = detail
        self.image = image
    }

    public static func success(_ detail: String) -> ToolResult { ToolResult(ok: true, detail: detail) }
    public static func failure(_ detail: String) -> ToolResult { ToolResult(ok: false, detail: detail) }
}

extension ToolResult: CustomStringConvertible {
    public var description: String { "ToolResult(\(ok ? "ok" : "fail"): \(detail))" }
}

// MARK: - 执行器

/// 工具执行器(注册表、门控中间件等都实现它;装饰器可层层套)。
public protocol ToolExecuting: Sendable {
    /// 本执行器可用的工具目录(原样喂给模型)
    var specs: [ToolSpec] { get }
    /// 执行一次调用。工具自身的失败用 `.failure` 表达;只有「中止整个任务」才抛错
    /// (CancellationError、GateDenied)。
    func execute(_ call: ToolCall) async throws -> ToolResult
}
