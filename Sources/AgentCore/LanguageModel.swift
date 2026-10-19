import Foundation

/// 一次模型请求(中立形态;各 provider 客户端负责翻译成线上协议)。
public struct ModelRequest: Sendable, Equatable {
    public let system: String
    public let items: [ConversationItem]
    public let tools: [ToolSpec]

    public init(system: String, items: [ConversationItem], tools: [ToolSpec] = []) {
        self.system = system
        self.items = items
        self.tools = tools
    }
}

/// 流式事件:零到多个文本增量,最后恰好一个 `done`。
public enum ModelEvent: Sendable, Equatable {
    case textDelta(String)
    case done(AssistantMessage)
}

/// 语言模型适配器(ADR-0001:换 provider/模型 = 换一个实现)。
public protocol LanguageModel: Sendable {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error>
}

/// 模型流没有给出 `done` 就结束了。
public struct ModelStreamIncomplete: Error, Sendable, Equatable {
    public init() {}
}

extension LanguageModel {
    /// 非流式便捷:收集到 `done` 为止。
    public func complete(_ request: ModelRequest) async throws -> AssistantMessage {
        for try await event in stream(request) {
            if case .done(let message) = event { return message }
        }
        try Task.checkCancellation()  // 取消时流静默结束,如实报取消
        throw ModelStreamIncomplete()
    }
}
