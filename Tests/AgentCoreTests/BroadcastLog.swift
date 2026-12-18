import Foundation
@testable import AgentCore

// 循环改成事件实例(ADR-0028)之后,测试里记播报、给尾部的小工具。

/// 记下来的播报:照旧枚举的形状。入账、读进输入、请求配置入账、压缩入账四种已随账退役(ADR-0033 第 11.3 节
/// 「八种播报」改订投影与收件口通知),循环只发下面四种流式与进行时的播报
enum Broadcast: Equatable {
    case thinking(step: Int)
    case textDelta(String)
    case executing(step: Int, call: ToolCall)
    case toolFinished(call: ToolCall, result: ToolResult)

    /// 把四种播报都记下来的挂钩,挂在 `events` 上;交回记录本
    @discardableResult
    static func recording(on events: LoopEvents, hook: String = "测试记录") -> BroadcastLog {
        let log = BroadcastLog()
        events.on(hook) { (event: Thinking) in log.add(.thinking(step: event.step)) }
        events.on(hook) { (event: TextDelta) in log.add(.textDelta(event.text)) }
        events.on(hook) { (event: Executing) in log.add(.executing(step: event.step, call: event.call)) }
        events.on(hook) { (event: ToolFinished) in log.add(.toolFinished(call: event.call, result: event.result)) }
        return log
    }
}

final class BroadcastLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Broadcast] = []

    func add(_ event: Broadcast) { lock.withLock { items.append(event) } }
    var all: [Broadcast] { lock.withLock { items } }
}

extension LoopEvents {
    /// 测试里照老样子给请求尾部:状态块(每步都会变的)与记忆目录(不常变的)各一个挂钩
    func tail(_ context: (any RuntimeContextProviding)?, catalog: (any RuntimeContextProviding)? = nil) -> LoopEvents {
        if let context { TailHook("状态块", keeping: .perStep, context, on: self) }
        if let catalog { TailHook("记忆目录", keeping: .steady, catalog, on: self) }
        return self
    }
}
