import Foundation

/// 步边界上的压缩检查口(ADR-0024 4.4 第 2 条、4.8 第 3 条):循环本身不懂压缩,
/// 同 `Sensing`、`ToolExecuting` 一样由外部注入。拿到当前的账,交回检查之后的账——
/// 不需要压缩就原样交回;压缩只在账尾追加(瘦身短版、检查点等,替换关系由账自己的标记表达),
/// 循环把多出来的条目逐条报 `LoopEvent.appended`。本步只留口,实现随压缩那一步接上。
public protocol Compacting: Sendable {
    func compact(_ ledger: Conversation) async -> Conversation
}

/// 不压缩(默认):原样交回。
public struct NoCompaction: Compacting {
    public init() {}
    public func compact(_ ledger: Conversation) async -> Conversation { ledger }
}
