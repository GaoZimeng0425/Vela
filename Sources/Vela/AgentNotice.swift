import AgentCore
import EventCore
import Foundation
import Session
import TaskBoard

/// 捎话(ADR-0043):主 Agent 与干活 Agent 用同一个工具、发同一种事件。正文的 `by`(main 或任务号)由这里写,模型填不了。
enum AgentNotice {
    static let toolName = TaskDispatchReceipt.toolName

    /// 事件是谁发的。只有没写 by 的旧事件按主 Agent;写了又不是 main 的一律当别的任务,写得怪也不抬成主 Agent
    static func sender(of event: SubscriberEvent) -> String {
        guard case .object(let body) = event.body, let by = body["by"] else { return AgentProfile.mainID }
        guard case .string(let name) = by else { return "?" }
        return name
    }

    /// 发一条 task.<kind>.notice。`target` 是任务号或 main;`sender` 同样。路由表里没有这条的不发,回执说清
    static func send(by sender: String, to target: String, kind: String, text: String, handle: EmitHandle,
                     done: String) async -> ToolResult {
        let type = "task.\(kind).notice"
        let receiver = kind == TaskEventType.mainKind ? TaskRouteRules.mainNodeID : kind
        guard await handle.canDeliver(type: type, to: receiver) else {
            return .failure("没有发出去:路由表里没有这条(\(type) → \(receiver))")
        }
        // 给主 Agent 的,事件主体记发它的任务号
        let subject = kind == TaskEventType.mainKind ? sender : target
        let event = SourceEvent(id: "\(subject):notice:\(UUID().uuidString.prefix(8))", type: type, subject: subject, summary: done,
                                body: .object(["text": .string(text), "by": .string(sender)]))
        guard await handle.emit(event) != nil else { return .failure("没有发出去(事件没记下)") }
        return .success(done)
    }
}

/// 干活 Agent 手里的捎话工具:只能捎话,派不了活。`send` 由任务池给(它知道这件任务的句柄)
struct PeerNoticeTool: ToolExecuting {
    let send: @Sendable (_ target: String, _ text: String) async -> ToolResult

    let specs = [ToolSpec(name: AgentNotice.toolName, description: """
    给别的任务或主 Agent 捎话(告诉它一件事、问一句、回话):task_id 填对方的任务号,或 main。\
    你自己的任务号写在第一条任务说明的开头。对方在忙就下一步读到,闲着或做完了就为它开一轮;发出去不等回音。
    """, parameters: [
        ToolParam(type: "string", name: "task_id", description: "对方的任务号,或 main"),
        ToolParam(type: "string", name: "notice", description: "要带的话,写清前因后果(对方看不到你的会话)"),
    ], needsFreshObservation: false)]

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard let target = MainAgentTools.text(call.arguments, "task_id"),
              let text = MainAgentTools.text(call.arguments, "notice") else {
            return .failure("捎话要带 task_id 与 notice;派活只有主 Agent 能做")
        }
        guard TaskDispatchReceipt.isWellFormedTaskID(target) else { return .failure("任务号「\(target)」写法不对") }
        return await send(target, text)
    }
}
