import Foundation

/// 一次请求里账以外的固定开头:系统提示词 + 工具定义(ADR-0024 4.8 第 3 条记账要算它们;
/// 第 3 步拼摘要请求时原样带上,命中供应商前缀缓存)。由循环在步边界交给压缩检查口。
public struct RequestPreamble: Sendable, Equatable {
    public let system: String
    public let tools: [ToolSpec]

    public init(system: String, tools: [ToolSpec] = []) {
        self.system = system
        self.tools = tools
    }
}

/// 步边界上的压缩检查口(ADR-0024 4.4 第 2 条、4.8 第 3 条):循环本身不懂压缩,
/// 同 `Sensing`、`ToolExecuting` 一样由外部注入。拿到当前的账与这次请求的固定开头,交回检查之后的账——
/// 不需要压缩就原样交回;压缩只在账尾追加(瘦身短版、检查点等,替换关系由账自己的标记表达)。
/// 循环按序号认多出来的条目:append 条目报 `LoopEvent.appended`,替换条目与留底清单报 `LoopEvent.compactionAppended`。
public protocol Compacting: Sendable {
    func compact(_ ledger: Conversation, preamble: RequestPreamble) async -> Conversation
}

/// 不压缩(默认):原样交回。
public struct NoCompaction: Compacting {
    public init() {}
    public func compact(_ ledger: Conversation, preamble: RequestPreamble) async -> Conversation { ledger }
}
