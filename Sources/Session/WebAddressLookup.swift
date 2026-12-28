import AgentCore
import Foundation
import SessionCore

/// 这个网址在这场会话里出现过没有(ADR-0048 第 8 条):直接从会话日志里查,不另记账。日志只追加,压缩过的旧内容也在。
/// 只认两种来源:这场会话的输入(定时除外),与 web_search / web_fetch 做成了的结果。
/// 模型写的都不算:派活说明、捎话、任务结果、定时、压缩摘要、别的工具的结果
enum WebAddressLookup {
    static let tools: Set<String> = ["web_search", "web_fetch"]

    static func covers(_ address: WebAddress, in events: [SessionEvent]) -> Bool {
        var calls: [String: ToolCallData] = [:]
        for event in events {
            var seen = SeenWebAddresses()
            switch event.data {
            case .toolCall(let call):
                calls[call.callId] = call
            case .toolResult(let data):
                guard data.message.isError != true, let call = calls[data.message.toolCallId], tools.contains(call.name) else {
                    continue
                }
                // 结果里回显了自己参数的话,参数里的网址仍是模型拼的
                seen.add(body(of: data, call: call), excluding: argument(of: call))
            case .userMessage(let message):
                // 压缩摘要是换掉一段的写法(replace),是模型写的
                guard message.source == .user, event.surfaceOp == .append, let text = input(message) else { continue }
                seen.add(text)
            default:
                continue
            }
            if seen.covers(address) { return true }
        }
        return false
    }

    private static func argument(of call: ToolCallData) -> String {
        let arguments = try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any]
        return arguments?[call.name == "web_search" ? "query" : "url"] as? String ?? ""
    }

    /// web_fetch 结果开头那行「网址:」是回显要读的网址,不参与认
    private static func body(of data: ToolResultData, call: ToolCallData) -> String {
        let text = SessionRequestAssembly.text(of: data.message.content)
        guard call.name == "web_fetch", text.hasPrefix("网址:") else { return text }
        return String(text.drop { $0 != "\n" })
    }

    /// 一条消息里算输入的那部分;不是输入返回 nil
    private static func input(_ message: SessionCore.UserMessage) -> String? {
        // 子任务与插件动作叫回来的结果、系统插话
        guard !message.id.hasPrefix(WorkerAgentRunner.resultMessagePrefix),
              !message.id.hasPrefix(MainAgentInput.systemNoticeIDPrefix) else { return nil }
        let text = SessionRequestAssembly.text(of: message.content)
        if let labelled = EventInputLabel.parse(text) {
            switch labelled.source {
            case .task: return nil
            // 定时的说明与标题可以是模型写的,建定时又不审批(ADR-0046 第 3 条)
            case .schedule: return nil
            // 插件动作的结果是工具结果;插件报来的事才是输入
            case .plugin where isActionOutcome(labelled.title): return nil
            default: return text
            }
        }
        // 干活 Agent 的开场:只有外来的资料段算,任务说明是派活方写的
        guard text.hasPrefix("〔任务 "), let head = text.split(separator: "\n").first,
              head.hasSuffix(WorkerAgentRunner.materialFlag + "〕"),
              let material = text.range(of: WorkerAgentRunner.materialSeparator, options: .backwards) else { return nil }
        return String(text[material.upperBound...])
    }

    /// 标题的写法见组装根的 PluginOutcome
    private static func isActionOutcome(_ title: String) -> Bool {
        [" 做成了", " 没做成", " 有结果了"].contains { title.hasSuffix($0) }
    }
}
