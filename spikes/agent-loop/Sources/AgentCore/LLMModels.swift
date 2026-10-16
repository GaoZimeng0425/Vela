import Foundation

// MARK: - 统一消息模型(适配器铁律:内部一套模型,两家 wire 格式由各 Client 序列化)

public enum Role: String, Sendable {
    case system, user, assistant, tool
}

public struct ImageBlock: Sendable {
    public let mediaType: String  // e.g. "image/jpeg"
    public let data: Data

    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }
}

public enum ContentBlock: Sendable {
    case text(String)
    case image(ImageBlock)
    /// assistant 侧:模型发起的工具调用(arguments 为原始 JSON 字符串,流式累积而成)
    case toolCall(id: String, name: String, argumentsJSON: String)
    /// 工具执行结果(Anthropic 放 user 消息,OpenAI 侧由适配器转 role=tool)
    case toolResult(id: String, name: String?, content: String, isError: Bool)
}

public struct Message: Sendable {
    public var role: Role
    public var blocks: [ContentBlock]

    public init(role: Role, blocks: [ContentBlock]) {
        self.role = role
        self.blocks = blocks
    }

    public static func user(_ text: String) -> Message {
        Message(role: .user, blocks: [.text(text)])
    }

    public static func assistant(_ text: String) -> Message {
        Message(role: .assistant, blocks: [.text(text)])
    }

    public var textOnly: String {
        blocks.compactMap { block -> String? in
            if case .text(let t) = block { return t }
            return nil
        }.joined()
    }
}

// MARK: - 请求

public struct ToolSchema: Sendable {
    public let name: String
    public let description: String
    /// JSON Schema 对象的 JSON 字符串,如 {"type":"object","properties":{...}}
    public let parametersJSON: String

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
}

public struct LLMRequest: Sendable {
    public var model: String
    public var system: String?
    public var messages: [Message]
    public var tools: [ToolSchema]
    public var maxTokens: Int
    public var temperature: Double?

    public init(
        model: String,
        system: String? = nil,
        messages: [Message],
        tools: [ToolSchema] = [],
        maxTokens: Int = 1024,
        temperature: Double? = nil
    ) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.maxTokens = maxTokens
        self.temperature = temperature
    }
}

// MARK: - 流式事件(所有适配器统一吐这套事件)

public enum StopReason: Sendable, Equatable {
    case endTurn
    case toolUse
    case maxTokens
    case other(String)
}

public struct TokenUsage: Sendable, Equatable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public init(inputTokens: Int? = nil, outputTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public enum StreamEvent: Sendable {
    case textDelta(String)
    /// 思考文本增量(GLM 的 delta.reasoning_content 等;不进最终回答)
    case thinkingDelta(String)
    case toolCallStart(id: String, name: String)
    /// 工具参数 JSON 的增量分片;同一 id 的分片按序拼接即为完整 arguments
    case toolCallDelta(id: String, jsonFragment: String)
    case messageDone(stopReason: StopReason, usage: TokenUsage?)
}

// MARK: - 适配器协议

public protocol LLMClient: Sendable {
    var name: String { get }
    /// 发起一次流式请求。AsyncThrowingStream 支持消费侧 Task 取消。
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<StreamEvent, Error>
}

// MARK: - 错误

public struct LLMError: Error, CustomStringConvertible {
    public let status: Int
    public let body: String
    public let clientName: String

    public init(status: Int, body: String, clientName: String) {
        self.status = status
        self.body = body
        self.clientName = clientName
    }

    public var description: String {
        "\(clientName) HTTP \(status): \(body.prefix(500))"
    }
}
