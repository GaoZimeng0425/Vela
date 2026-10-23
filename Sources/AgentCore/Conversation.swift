import Foundation

/// 一次观察(传感器每轮产出;与 provider 无关的中立形态)。
public struct Observation: Sendable, Equatable, Codable {
    /// 给模型读的文本(环境信息、AX 快照等,已渲染好)
    public let text: String
    /// 可选截图(JPEG;坐标契约:图像像素 = 屏幕点 1:1)
    public let imageJPEG: Data?
    /// 采集时间(unix 秒)
    public let capturedAt: TimeInterval

    public init(text: String, imageJPEG: Data? = nil, capturedAt: TimeInterval = 0) {
        self.text = text
        self.imageJPEG = imageJPEG
        self.capturedAt = capturedAt
    }
}

/// 模型的一条回复:文本 + 零到多个工具调用(空 = 收口)。
public struct AssistantMessage: Sendable, Equatable, Codable {
    public let text: String
    public let calls: [ToolCall]

    public init(text: String, calls: [ToolCall] = []) {
        self.text = text
        self.calls = calls
    }
}

/// 会话日志的一条记录。
public enum ConversationItem: Sendable, Equatable, Codable {
    /// 用户输入(话语/指令)
    case user(String)
    /// 传感器观察(屏幕/环境)
    case observation(Observation)
    /// 模型回复
    case assistant(AssistantMessage)
    /// 工具结果(callID 与 assistant 里的调用配对)
    case toolResult(callID: String, name: String, result: ToolResult)
}

/// 会话日志:只追加,是 Agent 的唯一事实来源。
/// 多轮追问、手势帧、持久化都只是往这里追加/序列化。
public struct Conversation: Sendable, Equatable, Codable {
    public private(set) var items: [ConversationItem]

    public init(items: [ConversationItem] = []) {
        self.items = items
    }

    public func appending(_ item: ConversationItem) -> Conversation {
        Conversation(items: items + [item])
    }

    public mutating func append(_ item: ConversationItem) {
        items.append(item)
    }

    /// 发给模型的视图:只保留最近 `keep` 条观察,更早的丢弃
    /// (工具执行后屏幕已变,旧观察只会误导模型并烧 token;日志本身不丢)。
    public func compactedForModel(keepingLatestObservations keep: Int = 1) -> [ConversationItem] {
        let observationIndices = items.indices.filter {
            if case .observation = items[$0] { return true }
            return false
        }
        let dropped = Set(observationIndices.dropLast(keep))
        return items.indices.filter { !dropped.contains($0) }.map { items[$0] }
    }

    /// 延续种子(ADR-0014):超出预算从最旧丢弃,头部留一行占位,总条数 ≤ `maxItems`。
    public func truncatedForContinuation(maxItems: Int) -> Conversation {
        guard items.count > maxItems else { return self }
        let dropped = items.count - maxItems + 1  // 占位占 1 条
        return Conversation(items: [.user("〔更早 \(dropped) 条已省略〕")] + items.suffix(maxItems - 1))
    }

    /// 剥离观察里的截图字节,文本保留(落盘不存图;延续场会重新采观察)。
    public func strippingImages() -> Conversation {
        Conversation(items: items.map { item in
            guard case .observation(let obs) = item, obs.imageJPEG != nil else { return item }
            return .observation(Observation(text: obs.text, imageJPEG: nil, capturedAt: obs.capturedAt))
        })
    }
}
