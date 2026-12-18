import Foundation

// 消息模型:对应 DSH llm/llm/src/message.ts(五种角色、MessageSource、构造助手)与
// llm/llm/src/types.ts:47-157(ContentBlockMap 及各块)、assistant-stream.ts:17-46(AssistantStreamRecord)、
// attachment/attachment/src/types.ts:11-45(附件引用)。
// DSH 的 Message 是按 role 判别的联合,每个角色一个接口、source 类型各不相同;
// Swift 里选了「每个角色一个结构体 + 一个枚举」的形状,比单个大结构体更贴近 DSH 的判别联合:
// system/assistant/tool 的 source 是强类型,`SessionMessage` 枚举负责按角色分发与编解码。
// 线上形状照 DSH:消息对象带 role/id/content/source,tool 角色另带 toolCallId/isError。

// MARK: - 附件引用

/// 一张已存图片的持久引用(DSH `ImageAttachmentRef`);字节与显示元数据由附件服务持有。
public struct ImageAttachmentRef: Sendable, Equatable, Codable {
    /// 不透明存储标识;绝不是文件系统路径或直链 URL。
    public var attachmentId: String
    /// 从存储字节核实过的媒体类型。
    public var mediaType: String
    /// 编码后的精确字节长度。
    public var bytes: Int
    /// 编码后的固有宽度(像素)。
    public var width: Int
    /// 编码后的固有高度(像素)。
    public var height: Int
    /// 去掉本地路径信息的可选显示名。
    public var name: String?
    /// EXIF 方向处理、归一化缩放之前的输入尺寸;只在归一化把图片变小时出现。
    public var originalDimensions: Dimensions?

    public struct Dimensions: Sendable, Equatable, Codable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    public init(attachmentId: String,
                mediaType: String,
                bytes: Int,
                width: Int,
                height: Int,
                name: String? = nil,
                originalDimensions: Dimensions? = nil) {
        self.attachmentId = attachmentId
        self.mediaType = mediaType
        self.bytes = bytes
        self.width = width
        self.height = height
        self.name = name
        self.originalDimensions = originalDimensions
    }
}

/// 一份逐字存储文件的持久引用(DSH `FileAttachmentRef`);attachmentId 是文件字节的 sha256。
public struct FileAttachmentRef: Sendable, Equatable, Codable {
    /// 不透明的内容寻址存储标识;绝不是文件系统路径或直链 URL。
    public var attachmentId: String
    /// 清理过的显示文件名,也是存储对象的叶子名。
    public var name: String
    /// 精确字节长度。
    public var bytes: Int

    public init(attachmentId: String, name: String, bytes: Int) {
        self.attachmentId = attachmentId
        self.name = name
        self.bytes = bytes
    }
}

// MARK: - 内容块

/// 纯文本,最终用户可见(DSH `TextBlock`)。
public struct TextBlock: Sendable, Equatable, Codable {
    public var type: String
    public var text: String

    public init(text: String) {
        self.type = "text"
        self.text = text
    }
}

/// 推理/思考内容,与可见文本分开(DSH `ReasoningBlock`)。
public struct ReasoningBlock: Sendable, Equatable, Codable {
    public var type: String
    public var text: String

    public init(text: String) {
        self.type = "reasoning"
        self.text = text
    }
}

/// 一张持久图片引用;块本身不分角色(DSH `ImageBlock`)。
public struct ImageBlock: Sendable, Equatable, Codable {
    public var type: String
    public var attachment: ImageAttachmentRef
    /// 来自持久的图片卸载决定或消息改写;每条路由发的是点名图片与其只读路径的占位文本,不发字节。
    public var offloaded: Bool?

    public init(attachment: ImageAttachmentRef, offloaded: Bool? = nil) {
        self.type = "image"
        self.attachment = attachment
        self.offloaded = offloaded
    }
}

/// 一份逐字文件引用,只用于 user 内容(DSH `FileBlock`);请求装配把每次出现投影成确定的占位文本。
public struct FileBlock: Sendable, Equatable, Codable {
    public var type: String
    public var attachment: FileAttachmentRef

    public init(attachment: FileAttachmentRef) {
        self.type = "file"
        self.attachment = attachment
    }
}

/// 模型请求的一次工具调用(DSH `ToolCallBlock`);arguments 是模型原样的 JSON 字符串。
public struct ToolCallBlock: Sendable, Equatable, Codable {
    public var type: String
    /// 提供方发的调用 id;与对应的工具结果相关联。
    public var id: ToolCallId
    public var name: String
    /// 模型原样的 JSON 字符串(不解析)。
    public var arguments: String

    public init(id: ToolCallId, name: String, arguments: String) {
        self.type = "tool-call"
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

/// 从 developer 事件引用的请求头里激活一个工具定义(DSH `ToolAdditionBlock`)。
public struct ToolAdditionBlock: Sendable, Equatable, Codable {
    public var type: String
    /// 在被引用的历史头里恰好命中一个工具的名字。
    public var toolName: String

    public init(toolName: String) {
        self.type = "tool-addition"
        self.toolName = toolName
    }
}

/// 记录按会话本地名字动态移除一个工具(DSH `ToolRemovalBlock`)。
public struct ToolRemovalBlock: Sendable, Equatable, Codable {
    public var type: String
    public var toolName: String

    public init(toolName: String) {
        self.type = "tool-removal"
        self.toolName = toolName
    }
}

/// 消息内容块:case 照 DSH `ContentBlockMap`(llm/llm/src/types.ts:144-152)。
/// 工具增删块只属于 developer 消息。线上形状是平铺的对象:判别键在 "type" 字段里。
/// DSH 的块表可合并扩展,运行时不校验块类型;本构建不认识的块照它放行,整个对象原样留在 `unknown` 里
/// (怎么解读交给模型接口那一层;本构建的校验只认得出它不是文本块)。
public enum ContentBlock: Sendable, Equatable {
    case text(TextBlock)
    case reasoning(ReasoningBlock)
    case image(ImageBlock)
    case file(FileBlock)
    case toolCall(ToolCallBlock)
    case toolAddition(ToolAdditionBlock)
    case toolRemoval(ToolRemovalBlock)
    /// 本构建不认识的块:类型与全部字段原样保留。
    case unknown(type: String, fields: JSONValue)

    private enum TypeKey: String, Decodable {
        case text
        case reasoning
        case image
        case file
        case toolCall = "tool-call"
        case toolAddition = "tool-addition"
        case toolRemoval = "tool-removal"
    }

    private enum CodingKeys: String, CodingKey {
        case type, text, attachment, offloaded, id, name, arguments, toolName
    }
}

extension ContentBlock: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch TypeKey(rawValue: type) {
        case .text:
            self = .text(TextBlock(text: try container.decode(String.self, forKey: .text)))
        case .reasoning:
            self = .reasoning(ReasoningBlock(text: try container.decode(String.self, forKey: .text)))
        case .image:
            self = .image(ImageBlock(
                attachment: try container.decode(ImageAttachmentRef.self, forKey: .attachment),
                offloaded: try container.decodeIfPresent(Bool.self, forKey: .offloaded)))
        case .file:
            self = .file(FileBlock(attachment: try container.decode(FileAttachmentRef.self, forKey: .attachment)))
        case .toolCall:
            self = .toolCall(ToolCallBlock(
                id: try container.decode(String.self, forKey: .id),
                name: try container.decode(String.self, forKey: .name),
                arguments: try container.decode(String.self, forKey: .arguments)))
        case .toolAddition:
            self = .toolAddition(ToolAdditionBlock(toolName: try container.decode(String.self, forKey: .toolName)))
        case .toolRemoval:
            self = .toolRemoval(ToolRemovalBlock(toolName: try container.decode(String.self, forKey: .toolName)))
        case nil:
            self = .unknown(type: type, fields: try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        // 不认识的块整个对象原样写回:它没有固定的键,走单值容器,不建键容器。
        if case .unknown(_, let fields) = self {
            var single = encoder.singleValueContainer()
            try single.encode(fields)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let block):
            try container.encode("text", forKey: .type)
            try container.encode(block.text, forKey: .text)
        case .reasoning(let block):
            try container.encode("reasoning", forKey: .type)
            try container.encode(block.text, forKey: .text)
        case .image(let block):
            try container.encode("image", forKey: .type)
            try container.encode(block.attachment, forKey: .attachment)
            try container.encodeIfPresent(block.offloaded, forKey: .offloaded)
        case .file(let block):
            try container.encode("file", forKey: .type)
            try container.encode(block.attachment, forKey: .attachment)
        case .toolCall(let block):
            try container.encode("tool-call", forKey: .type)
            try container.encode(block.id, forKey: .id)
            try container.encode(block.name, forKey: .name)
            try container.encode(block.arguments, forKey: .arguments)
        case .toolAddition(let block):
            try container.encode("tool-addition", forKey: .type)
            try container.encode(block.toolName, forKey: .toolName)
        case .toolRemoval(let block):
            try container.encode("tool-removal", forKey: .type)
            try container.encode(block.toolName, forKey: .toolName)
        case .unknown:
            // 上面已经原样写回并返回。
            break
        }
    }
}

// MARK: - 消息来源

/// 模型消息的来源与适配器私有的回放数据(DSH `ModelMessageSource` + `AssistantProviderMetadata`)。
public struct ModelMessageSource: Sendable, Equatable, Codable {
    public var kind: String
    /// 产出这条消息的提供方路由。
    public var provider: String
    /// 产出这条消息的提供方模型 id。
    public var model: String
    /// 回放提供方响应所需的无损 JSON 适配器状态,对核心不透明。
    public var replayState: JSONValue?

    public init(provider: String, model: String, replayState: JSONValue? = nil) {
        self.kind = "model"
        self.provider = provider
        self.model = model
        self.replayState = replayState
    }
}

/// 工具角色消息的来源(DSH `ToolMessageSource`)。
public struct ToolMessageSource: Sendable, Equatable, Codable {
    public var kind: String
    /// 这条结果回答的调用 id。
    public var callId: ToolCallId

    public init(callId: ToolCallId) {
        self.kind = "tool"
        self.callId = callId
    }
}

/// 一条系统消息里,一个来源的有效指令段与关联通知(DSH `SystemPromptSectionState`)。
public struct SystemPromptSection: Sendable, Equatable, Codable {
    /// 稳定的注册名。
    public var name: String
    /// active:这条记录供给有效指令;retired:这条记录退掉该来源。
    public var state: State
    /// 与该来源关联的通知块的下标;与其他来源的各块都不相交。
    public var noticeIndex: [Int]?

    public enum State: Sendable, Equatable {
        /// 按提示词顺序递增;同序按名字的码元序破平。
        case active(order: Int, contentIndex: Int)
        /// 退场不带指令文本。
        case retired
    }

    public init(name: String, state: State, noticeIndex: [Int]? = nil) {
        self.name = name
        self.state = state
        self.noticeIndex = noticeIndex
    }

    private enum CodingKeys: String, CodingKey {
        case name, state, order, contentIndex, noticeIndex
    }
}

extension SystemPromptSection {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.noticeIndex = try container.decodeIfPresent([Int].self, forKey: .noticeIndex)
        switch try container.decode(String.self, forKey: .state) {
        case "active":
            self.state = .active(order: try container.decode(Int.self, forKey: .order),
                                 contentIndex: try container.decode(Int.self, forKey: .contentIndex))
        case "retired":
            // DSH types:retired 的 contentIndex 是 never;带了这个键就是非法形状。
            if try container.decodeIfPresent(Int.self, forKey: .contentIndex) != nil {
                throw DecodingError.dataCorruptedError(forKey: .contentIndex, in: container,
                                                       debugDescription: "retired system section must not carry contentIndex")
            }
            self.state = .retired
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .state, in: container,
                                                   debugDescription: "unknown system section state \"\(other)\"")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(noticeIndex, forKey: .noticeIndex)
        switch state {
        case .active(let order, let contentIndex):
            try container.encode("active", forKey: .state)
            try container.encode(order, forKey: .order)
            try container.encode(contentIndex, forKey: .contentIndex)
        case .retired:
            try container.encode("retired", forKey: .state)
        }
    }
}

/// 系统提示词生产方给的来源(DSH `SystemPromptMessageSource`)。
public struct SystemPromptMessageSource: Sendable, Equatable, Codable {
    public var kind: String
    /// 从这条消息起是本来源的独占指引;更早的消息保持原位。
    public var complete: Bool?
    /// 原始接纳压过所有已接纳来源;缺省是增量。
    public var reset: Bool?
    /// 引用指令块与通知块的来源状态;旧的整段提示词消息没有这个字段。
    public var sections: [SystemPromptSection]?

    public init(complete: Bool? = nil, reset: Bool? = nil, sections: [SystemPromptSection]? = nil) {
        self.kind = "system-prompt"
        self.complete = complete
        self.reset = reset
        self.sections = sections
    }

    private enum CodingKeys: String, CodingKey {
        case kind, complete, reset, sections
    }
}

extension SystemPromptMessageSource {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try container.decode(String.self, forKey: .kind)
        self.complete = try container.decodeIfPresent(Bool.self, forKey: .complete)
        self.reset = try container.decodeIfPresent(Bool.self, forKey: .reset)
        self.sections = try container.decodeIfPresent([SystemPromptSection].self, forKey: .sections)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(complete, forKey: .complete)
        try container.encodeIfPresent(reset, forKey: .reset)
        try container.encodeIfPresent(sections, forKey: .sections)
    }
}

/// 上下文快照的一路贡献:哪个子系统的、给模型看的原文(llm/src/message.ts:95-100)。
public struct ContextSnapshotSection: Sendable, Equatable, Codable {
    /// 贡献方的名字。
    public var name: String
    /// 那一路给模型看的文本,与拼请求时一字不差。
    public var text: String

    public init(name: String, text: String) {
        self.name = name
        self.text = text
    }
}

/// 生产方声明的「这份上下文是什么形态」(llm/src/message.ts:102-126 的 `ContextForm`)。
public enum ContextForm: String, Sendable, Equatable, Codable {
    case instructions
    case catalog
    case snapshot
    case notice
    case relay
    case recall
}

/// `runtime-context` 来源带的字段(DSH `ContextFormed`,llm/src/message.ts:111-126):
/// `form` 可以不声明——没声明的上下文是文档写明的缺省,「更早的 runtime-context 消息可以不带
/// 结构化的快照贡献」(runtime-context.ts:30);声明了 `snapshot` 就必须带 `sections`,声明了
/// `notice` 就必须带 `summary`,其余形态不带额外字段(追加时校验,见 `assertMessageEventShape`)。
public struct RuntimeContextMessageSource: Sendable, Equatable, Codable {
    public var form: ContextForm?
    /// `form` 是 `snapshot` 时的各路贡献,按拼装顺序。
    public var sections: [ContextSnapshotSection]?
    /// `form` 是 `notice` 时的一行说明。
    public var summary: String?

    public init(form: ContextForm? = nil, sections: [ContextSnapshotSection]? = nil, summary: String? = nil) {
        self.form = form
        self.sections = sections
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case kind, form, sections, summary
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        form = try container.decodeIfPresent(ContextForm.self, forKey: .form)
        sections = try container.decodeIfPresent([ContextSnapshotSection].self, forKey: .sections)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("runtime-context", forKey: .kind)
        try container.encodeIfPresent(form, forKey: .form)
        try container.encodeIfPresent(sections, forKey: .sections)
        try container.encodeIfPresent(summary, forKey: .summary)
    }
}

/// 消息(或注入内容)从哪来,用核心自己的词表(DSH `MessageSourceMap`)。
/// DSH 的表可由插件声明合并扩展,消费者对不认识的 kind 放行、原样带着走;这里照它:认识的五种
/// 解成带类型的分支(`runtime-context` 是 DSH 循环自己往表里声明的一种,runtime-context.ts:14),
/// 其余整个来源对象原样留在 `unknown` 里,读写不丢,也不因此拒绝整条事件
/// (与事件类型不同:事件类型不认识又没标可忽略才拒绝,见 `SessionEventData`)。
public enum MessageSource: Sendable, Equatable {
    case user
    case model(ModelMessageSource)
    case tool(ToolMessageSource)
    case systemPrompt(SystemPromptMessageSource)
    /// 运行时上下文快照(Vela 的观察条目走它,ADR-0033 第 1 节第 9 条)。
    case runtimeContext(RuntimeContextMessageSource)
    /// 本构建不认识的来源:判别键与全部字段原样保留。
    case unknown(kind: String, fields: JSONValue)

    /// 来源的判别键,与 DSH 的 `kind` 字段逐字相同。
    public var kind: String {
        switch self {
        case .user: return "user"
        case .model: return "model"
        case .tool: return "tool"
        case .systemPrompt: return "system-prompt"
        case .runtimeContext: return "runtime-context"
        case .unknown(let kind, _): return kind
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, provider, model, replayState, callId, complete, reset, sections, form
    }
}

extension MessageSource: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "user":
            self = .user
        case "model":
            self = .model(try ModelMessageSource(from: decoder))
        case "tool":
            self = .tool(try ToolMessageSource(from: decoder))
        case "system-prompt":
            self = .systemPrompt(try SystemPromptMessageSource(from: decoder))
        case "runtime-context":
            // 形态是本构建不认识的(更新的构建写的新形态):同不认识的来源一样放行,整个来源对象原样留着,
            // 不因此拒绝整条事件;认识 的形态照旧解成带类型的,别的解码错误照旧报出来
            let form = try container.decodeIfPresent(String.self, forKey: .form)
            if let form, ContextForm(rawValue: form) == nil {
                self = .unknown(kind: "runtime-context", fields: try JSONValue(from: decoder))
            } else {
                self = .runtimeContext(try RuntimeContextMessageSource(from: decoder))
            }
        case let other:
            self = .unknown(kind: other, fields: try JSONValue(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .user:
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(kind, forKey: .kind)
        case .model(let source):
            try source.encode(to: encoder)
        case .tool(let source):
            try source.encode(to: encoder)
        case .systemPrompt(let source):
            try source.encode(to: encoder)
        case .runtimeContext(let source):
            try source.encode(to: encoder)
        case .unknown(_, let fields):
            var container = encoder.singleValueContainer()
            try container.encode(fields)
        }
    }
}

// MARK: - 各角色消息

/// 五种角色的公共字段(DSH `MessageBase`):稳定身份、模型可见的块、生产方给的来源。
public struct UserMessage: Sendable, Equatable, Codable {
    /// 稳定身份,跨每种表示边界保持不变。
    public var id: MessageId
    /// 消息角色,线上恒为 "user"。
    public var role: String
    /// 模型可见的块,原样进模型历史。
    public var content: [ContentBlock]
    /// 生产方给的来源;user 消息可带任何生产方的 kind。
    public var source: MessageSource

    public init(id: MessageId, content: [ContentBlock], source: MessageSource) {
        self.id = id
        self.role = "user"
        self.content = content
        self.source = source
    }
}

/// 会话的增量变更,按会话顺序进历史;目前是工具的增与删(DSH `DeveloperMessage`)。
public struct DeveloperMessage: Sendable, Equatable, Codable {
    public var id: MessageId
    public var role: String
    public var content: [ContentBlock]
    public var source: MessageSource

    public init(id: MessageId, content: [ContentBlock], source: MessageSource) {
        self.id = id
        self.role = "developer"
        self.content = content
        self.source = source
    }
}

/// 系统提示词生产方渲染出的系统消息;空内容等于不发提示词(DSH `SystemMessage`)。
public struct SystemMessage: Sendable, Equatable, Codable {
    public var id: MessageId
    public var role: String
    public var content: [ContentBlock]
    /// 必须是 system-prompt 来源。
    public var source: SystemPromptMessageSource

    public init(id: MessageId, content: [ContentBlock], source: SystemPromptMessageSource) {
        self.id = id
        self.role = "system"
        self.content = content
        self.source = source
    }
}

/// 模型产出的助手消息(DSH `AssistantMessage`)。
public struct AssistantMessage: Sendable, Equatable, Codable {
    public var id: MessageId
    public var role: String
    public var content: [ContentBlock]
    /// 必须是 model 来源。
    public var source: ModelMessageSource

    public init(id: MessageId, content: [ContentBlock], source: ModelMessageSource) {
        self.id = id
        self.role = "assistant"
        self.content = content
        self.source = source
    }
}

/// 一等工具角色消息,回答一次工具调用(DSH `ToolResultMessage`)。
public struct ToolResultMessage: Sendable, Equatable, Codable {
    public var id: MessageId
    public var role: String
    public var content: [ContentBlock]
    /// 必须是 tool 来源。
    public var source: ToolMessageSource
    /// 这条消息回答的调用 id;与 source.callId 必须一致(校验钉住)。
    public var toolCallId: ToolCallId
    /// 这次工具调用是否失败。
    public var isError: Bool?

    public init(id: MessageId, content: [ContentBlock], source: ToolMessageSource, toolCallId: ToolCallId? = nil, isError: Bool? = nil) {
        self.id = id
        self.role = "tool"
        self.content = content
        self.source = source
        self.toolCallId = toolCallId ?? source.callId
        self.isError = isError
    }
}

/// 任意持久会话消息,按 role 判别(DSH `Message`)。派生历史返回这个类型。
public enum SessionMessage: Sendable, Equatable {
    case system(SystemMessage)
    case developer(DeveloperMessage)
    case user(UserMessage)
    case assistant(AssistantMessage)
    case tool(ToolResultMessage)

    /// 角色字符串,与 DSH 的 role 逐字相同。
    public var role: String {
        switch self {
        case .system: return "system"
        case .developer: return "developer"
        case .user: return "user"
        case .assistant: return "assistant"
        case .tool: return "tool"
        }
    }

    public var id: MessageId {
        switch self {
        case .system(let m): return m.id
        case .developer(let m): return m.id
        case .user(let m): return m.id
        case .assistant(let m): return m.id
        case .tool(let m): return m.id
        }
    }

    public var content: [ContentBlock] {
        switch self {
        case .system(let m): return m.content
        case .developer(let m): return m.content
        case .user(let m): return m.content
        case .assistant(let m): return m.content
        case .tool(let m): return m.content
        }
    }

    /// 来源的统一视图;system/assistant/tool 各自的强类型在这里折成核心枚举。
    public var source: MessageSource {
        switch self {
        case .system(let m): return .systemPrompt(m.source)
        case .developer(let m): return m.source
        case .user(let m): return m.source
        case .assistant(let m): return .model(m.source)
        case .tool(let m): return .tool(m.source)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, content, source, toolCallId, isError
    }
}

extension SessionMessage: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let content = try container.decode([ContentBlock].self, forKey: .content)
        switch try container.decode(String.self, forKey: .role) {
        case "system":
            self = .system(try SystemMessage(id: id, content: content,
                                             source: try container.decode(SystemPromptMessageSource.self, forKey: .source)))
        case "developer":
            self = .developer(try DeveloperMessage(id: id, content: content,
                                                   source: try container.decode(MessageSource.self, forKey: .source)))
        case "user":
            self = .user(try UserMessage(id: id, content: content,
                                         source: try container.decode(MessageSource.self, forKey: .source)))
        case "assistant":
            self = .assistant(try AssistantMessage(id: id, content: content,
                                                   source: try container.decode(ModelMessageSource.self, forKey: .source)))
        case "tool":
            self = .tool(try ToolResultMessage(from: decoder))
        case let role:
            throw DecodingError.dataCorruptedError(forKey: .role, in: container,
                                                   debugDescription: "unknown message role \"\(role)\"")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
        switch self {
        case .system(let m):
            try container.encode(m.source, forKey: .source)
        case .developer(let m):
            try container.encode(m.source, forKey: .source)
        case .user(let m):
            try container.encode(m.source, forKey: .source)
        case .assistant(let m):
            try container.encode(m.source, forKey: .source)
        case .tool(let m):
            try container.encode(m.source, forKey: .source)
            try container.encode(m.toolCallId, forKey: .toolCallId)
            try container.encodeIfPresent(m.isError, forKey: .isError)
        }
    }
}

// MARK: - 构造助手(对应 message.ts:223-332)

/// 造一条带新身份的用户消息(DSH `createUserMessage`)。
public func createUserMessage(content: [ContentBlock], source: MessageSource) -> UserMessage {
    UserMessage(id: UUID().uuidString, content: content, source: source)
}

/// 造一条带新身份的 developer 消息(DSH `createDeveloperMessage`)。
public func createDeveloperMessage(content: [ContentBlock], source: MessageSource) -> DeveloperMessage {
    DeveloperMessage(id: UUID().uuidString, content: content, source: source)
}

/// 造一条带新身份的模型助手消息(DSH `createAssistantMessage`;source 的 kind 固定 model)。
public func createAssistantMessage(content: [ContentBlock], provider: String, model: String) -> AssistantMessage {
    AssistantMessage(id: UUID().uuidString, content: content, source: ModelMessageSource(provider: provider, model: model))
}

/// 造一条带新身份的系统消息:空文本记「没有系统提示词」(content 为空),否则一个文本块
/// (DSH `createSystemMessage`)。
public func createSystemMessage(_ text: String) -> SystemMessage {
    SystemMessage(id: UUID().uuidString,
                  content: text.isEmpty ? [] : [ContentBlock.text(TextBlock(text: text))],
                  source: SystemPromptMessageSource())
}

/// 一次工具调用结果的输入(DSH `ToolResultMessageInput`)。
public struct ToolResultMessageInput: Sendable, Equatable {
    public var callId: ToolCallId
    public var content: [ContentBlock]
    public var isError: Bool

    public init(callId: ToolCallId, content: [ContentBlock], isError: Bool) {
        self.callId = callId
        self.content = content
        self.isError = isError
    }
}

/// 造一条带新身份的工具结果消息,toolCallId 与 source.callId 保持一致(DSH `createToolResultMessage`)。
public func createToolResultMessage(_ input: ToolResultMessageInput) -> ToolResultMessage {
    ToolResultMessage(id: UUID().uuidString,
                      content: input.content,
                      source: ToolMessageSource(callId: input.callId),
                      toolCallId: input.callId,
                      isError: input.isError)
}

// MARK: - 助手逐字流(对应 assistant-stream.ts:17-46)

/// 一段打包的文本/推理增量:time0 起按 dt(毫秒)逐个到达的 texts(DSH 两种 chunks 记录)。
public struct AssistantTextChunkRun: Sendable, Equatable, Codable {
    /// 本段首块到达的时刻(Unix 毫秒)。
    public var time0: Int64
    /// 块在消息内容里的下标。
    public var index: Int
    /// 每个增量相对前一个的毫秒数。
    public var dt: [Int]
    /// 增量文本,按到达顺序。
    public var texts: [String]

    public init(time0: Int64, index: Int, dt: [Int], texts: [String]) {
        self.time0 = time0
        self.index = index
        self.dt = dt
        self.texts = texts
    }
}

/// 一段打包的工具调用增量(DSH `tool-call-chunks`);参数保持原样分段,不在边界拼接。
public struct AssistantToolCallChunkRun: Sendable, Equatable, Codable {
    public var time0: Int64
    public var index: Int
    public var dt: [Int]
    public var id: ToolCallId
    /// 工具名,可能在增量中后才出现。
    public var name: String?
    /// 参数 JSON 字符串的增量,按到达顺序。
    public var args: [String]

    public init(time0: Int64, index: Int, dt: [Int], id: ToolCallId, name: String? = nil, args: [String]) {
        self.time0 = time0
        self.index = index
        self.dt = dt
        self.id = id
        self.name = name
        self.args = args
    }
}

/// 持久助手事件里内嵌的无损紧凑流记录(DSH `AssistantStreamRecord`)。
/// 前三种是打包的增量段;`chunk` 是一条不打包的原始流块(usage、finish 等),
/// DSH 里它是 StreamChunk 联合 —— 那是适配器词表,会话层从不解读它(index.ts:381
/// 「Embedded Assistant streams remain opaque」),这里收成 JSONValue:
/// 不认识的新块类型也能无损读回,不把整个流子系统的类型拖进本模块。
public enum AssistantStreamRecord: Sendable, Equatable {
    case textChunks(AssistantTextChunkRun)
    case reasoningChunks(AssistantTextChunkRun)
    case toolCallChunks(AssistantToolCallChunkRun)
    /// 单条原始流块:time 是到达时刻,chunk 是适配器的原始块(对会话层不透明)。
    case chunk(time: Int64, chunk: JSONValue)

    private enum TypeKey: String, Decodable {
        case textChunks = "text-chunks"
        case reasoningChunks = "reasoning-chunks"
        case toolCallChunks = "tool-call-chunks"
        case chunk
    }

    private enum CodingKeys: String, CodingKey {
        case type, time0, index, dt, texts, id, name, args, time, chunk
    }
}

extension AssistantStreamRecord: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(TypeKey.self, forKey: .type) {
        case .textChunks:
            self = .textChunks(try AssistantTextChunkRun(from: decoder))
        case .reasoningChunks:
            self = .reasoningChunks(try AssistantTextChunkRun(from: decoder))
        case .toolCallChunks:
            self = .toolCallChunks(try AssistantToolCallChunkRun(from: decoder))
        case .chunk:
            self = .chunk(time: try container.decode(Int64.self, forKey: .time),
                          chunk: try container.decode(JSONValue.self, forKey: .chunk))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .textChunks(let run):
            try container.encode("text-chunks", forKey: .type)
            try run.encode(to: encoder)
        case .reasoningChunks(let run):
            try container.encode("reasoning-chunks", forKey: .type)
            try run.encode(to: encoder)
        case .toolCallChunks(let run):
            try container.encode("tool-call-chunks", forKey: .type)
            try run.encode(to: encoder)
        case .chunk(let time, let chunk):
            try container.encode("chunk", forKey: .type)
            try container.encode(time, forKey: .time)
            try container.encode(chunk, forKey: .chunk)
        }
    }
}
