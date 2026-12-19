import Foundation

// 循环的八种播报(ADR-0028 第 3 节):只通知、不返回结论。原先是一个枚举(`LoopEvent`),拆成了八个事件类型,行为不变。
// 会话核心改成事件日志之后(ADR-0033 第 11.3 节「八种播报」),入账、读进输入、请求配置入账、压缩入账四种随账退役:
// 循环不再发它们,它们原先带出的信息都是会话日志里的事件,界面与收件口改订阅投影变更与收件口通知。
// 这四个类型暂留到运行器改接新收件口(戊块)时一起删,免得还没改写的调用方编不过。

// MARK: - 八种播报(只通知,不返回结论)

/// 思考中:每一步发请求之前。会话记录记这一步开始,浮窗与对话窗口开新草稿
public struct Thinking: LoopEvent, Equatable {
    public typealias Reply = Void
    public let step: Int

    public init(step: Int) { self.step = step }

    public static let name = "agent/assistant-stream-start"
}

/// 文字增量:模型每吐一段字
public struct TextDelta: LoopEvent, Equatable {
    public typealias Reply = Void
    public let text: String

    public init(_ text: String) { self.text = text }

    public static let name = "agent/assistant-stream-chunk"
}

/// 执行中:每个调用送进执行器之前
public struct Executing: LoopEvent, Equatable {
    public typealias Reply = Void
    public let step: Int
    public let call: ToolCall

    public init(step: Int, call: ToolCall) {
        self.step = step
        self.call = call
    }

    public static let name = "tools/executing"
}

/// 执行完:调用返回
public struct ToolFinished: LoopEvent, Equatable {
    public typealias Reply = Void
    public let call: ToolCall
    public let result: ToolResult

    public init(call: ToolCall, result: ToolResult) {
        self.call = call
        self.result = result
    }

    public static let name = "tools/result"
}

/// 入账:账上每追加一条会话条目(含中止补配对)。带着账序号与模型回复的请求戳。
/// 从收件口读走的输入走 `InputRead`,不重复报。
/// 已退役(ADR-0033):循环不再发,类型暂留(见文件头)
public struct Appended: LoopEvent, Equatable {
    public typealias Reply = Void
    public let entry: LedgerEntry

    public init(entry: LedgerEntry) { self.entry = entry }

    public static let name = "appended"
}

/// 读进输入:步边界读进一条插队,已入账成 user 条目。带着事件 id,会话记录据此把条目与进格时的旁注对上。
/// 已退役(ADR-0033):循环不再发,类型暂留(见文件头)
public struct InputRead: LoopEvent, Equatable {
    public typealias Reply = Void
    public let message: InboxMessage
    public let seq: Int

    public init(_ message: InboxMessage, seq: Int) {
        self.message = message
        self.seq = seq
    }

    public static let name = "inputRead"
}

/// 请求配置入账:记下一条请求配置(ADR-0024 4.8 第 9 条)。不进任何投影,只给会话记录落盘。
/// 已退役(ADR-0033):循环不再发,类型暂留(见文件头)
public struct RequestAppended: LoopEvent, Equatable {
    public typealias Reply = Void
    public let entry: LedgerEntry

    public init(entry: LedgerEntry) { self.entry = entry }

    public static let name = "requestAppended"
}

/// 压缩入账:压缩口在步边界追加了不进原样投影的账条目(替换条目、压缩记录)。给人看的视图不显示它;
/// `CheckpointRecord` 从这里挑检查点。
/// 已退役(ADR-0033):循环不再发,类型暂留(见文件头)
public struct CompactionAppended: LoopEvent, Equatable {
    public typealias Reply = Void
    public let entry: LedgerEntry

    public init(entry: LedgerEntry) { self.entry = entry }

    public static let name = "compactionAppended"
}
