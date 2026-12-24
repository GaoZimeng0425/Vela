import AgentCore
import EventCore
import Foundation
import Session
import TaskBoard

/// 捎话(ADR-0043):主 Agent 与干活 Agent 用同一个工具、发同一种事件。正文的 `by`(main 或任务号)由这里写,模型填不了。
enum AgentNotice {
    static let toolName = TaskDispatchReceipt.toolName

    /// 别的任务发的、编号读不出
    static let unreadableSender = "?"

    /// 事件是谁发的。是不是主 Agent 只看 hub 盖的来源:正文落库时过密钥脱敏,`by` 只用来认是哪件任务
    static func sender(of event: SubscriberEvent) -> String {
        guard event.source != TaskRouteRules.mainNodeID else { return AgentProfile.mainID }
        guard case .object(let body) = event.body, case .string(let by)? = body["by"], by != AgentProfile.mainID,
              TaskDispatchReceipt.isWellFormedTaskID(by) else { return unreadableSender }
        return by
    }

    /// 发一条 task.<kind>.notice。`target` 是任务号或 main;`sender` 同样。路由表里没有这条的不发,回执说清
    static func send(by sender: String, to target: String, kind: String, text: String, handle: EmitHandle,
                     done: String, beforeEmit: (@MainActor () async -> Void)? = nil) async -> ToolResult {
        // 与 Webhook 正文同一个上限;超了不截断,让发的一方改走文件
        let size = text.utf8.count
        guard size <= EntryEventText.materialLimit else {
            return .failure("没有发出去:太长(\(size) 字节,上限 \(EntryEventText.materialLimit / 1024) KiB),写进文件再把路径捎过去")
        }
        let type = "task.\(kind).notice"
        let receiver = kind == TaskEventType.mainKind ? TaskRouteRules.mainNodeID : kind
        guard await handle.canDeliver(type: type, to: receiver) else {
            return .failure("没有发出去:路由表里没有这条(\(type) → \(receiver))")
        }
        // 给主 Agent 的,事件主体记发它的任务号
        let subject = kind == TaskEventType.mainKind ? sender : target
        let event = SourceEvent(id: "\(subject):notice:\(UUID().uuidString.prefix(8))", type: type, subject: subject, summary: done,
                                body: .object(["text": .string(text), "by": .string(sender)]))
        await beforeEmit?()
        guard let sent = await handle.emit(event) else { return .failure("没有发出去(事件没记下)") }
        // 查过路由、交出去之前路由表换了:这条没有投给任何人,照没发出去说(「在路上」的记数由调用方减掉)
        guard await handle.wasRouted(sent, to: receiver) else {
            return .failure("没有发出去:路由表刚换过,这条送不到 \(receiver)")
        }
        return .success(done)
    }
}
