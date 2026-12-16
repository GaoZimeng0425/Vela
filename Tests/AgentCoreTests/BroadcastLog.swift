import Foundation
@testable import AgentCore

// 循环改成事件实例(ADR-0028)之后,测试里记播报、给尾部的小工具。

/// 记下来的播报:照旧枚举的形状(八种播报各一档)。枚举拆成了八个事件类型,行为不该变,断言照旧按它写
enum Broadcast: Equatable {
    case thinking(step: Int)
    case textDelta(String)
    case executing(step: Int, call: ToolCall)
    case toolFinished(call: ToolCall, result: ToolResult)
    case appended(LedgerEntry)
    case inputRead(InboxMessage, seq: Int)
    case requestAppended(LedgerEntry)
    case compactionAppended(LedgerEntry)

    /// 把八种播报都记下来的挂钩,挂在 `events` 上;交回记录本
    @discardableResult
    static func recording(on events: LoopEvents, hook: String = "测试记录") -> BroadcastLog {
        let log = BroadcastLog()
        events.on(hook) { (event: Thinking) in log.add(.thinking(step: event.step)) }
        events.on(hook) { (event: TextDelta) in log.add(.textDelta(event.text)) }
        events.on(hook) { (event: Executing) in log.add(.executing(step: event.step, call: event.call)) }
        events.on(hook) { (event: ToolFinished) in log.add(.toolFinished(call: event.call, result: event.result)) }
        events.on(hook) { (event: Appended) in log.add(.appended(event.entry)) }
        events.on(hook) { (event: InputRead) in log.add(.inputRead(event.message, seq: event.seq)) }
        events.on(hook) { (event: RequestAppended) in log.add(.requestAppended(event.entry)) }
        events.on(hook) { (event: CompactionAppended) in log.add(.compactionAppended(event.entry)) }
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
