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

    public init(system: String, items: [ConversationItem], tools: [ToolSpec] = [], runtimeContext: String? = nil,
                controls: RequestControls = RequestControls()) {
        self.system = system
        self.items = items
        self.tools = tools
        self.runtimeContext = runtimeContext
        self.controls = controls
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

/// 模型接口拒收:请求超出模型的上下文窗口(各 provider 客户端按自己的错误码/文案识别后抛它)。
/// 循环收到后强制压缩一次再重发(ADR-0024 4.8 第 3 条),仍超长才按模型出错收尾。
public struct ContextWindowExceeded: Error, Sendable, Equatable, LocalizedError {
    /// 端点原话(截短后给人看)
    public let detail: String

    public init(detail: String) {
        self.detail = detail
    }

    public var errorDescription: String? {
        "上下文超长:" + String(detail.prefix(120)).replacingOccurrences(of: "\n", with: " ")
    }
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
