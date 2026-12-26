import EventCore
import Foundation
import Session
import TaskBoard

/// 动作的结果事件与它给 agent 看的写法(设计 d.6)。
///
/// 编号固定为 `outcome:<动作号>`:一件动作只会有一份结果,补发、重发都撞不出第二份(判了不确定之后才到的真结果另算一条)。
/// 正文里 `to` 是收件人(程序写的,服务碰不到),`message` 是本应用的话,`content` 是服务回的话(外来文字,进围栏)。
enum PluginOutcome {
    enum Kind: String {
        case completed, answered, failed
    }

    /// 做成了、没写 `answers` 的那一行里,服务回的话最多带这么多字节
    static let completionLimit = 2 * 1024
    /// 这一行的开头(对话窗口只显示这一行)
    static let completionPrefix = ChatProjection.pluginResultPrefix

    /// `action` 是那条 `action.<插件>.<动作>` 事件
    static func event(_ kind: Kind, for action: SubscriberEvent, number: String, sure: Bool, message: String,
                      content: String? = nil, late: Bool = false) -> SourceEvent {
        var body: [String: JSON] = ["sure": .bool(sure), "message": .string(message)]
        body["content"] = content.map(JSON.string)
        if case .object(let asked) = action.body {
            body["to"] = asked["by"]
            // 哪件任务叫的:结果往上交时收件人会改,这一项不改
            if asked["by"] != .string(TaskEventType.mainKind) { body["task"] = asked["by"] }
        }
        return SourceEvent(id: "outcome:\(number)" + (late ? ":late" : ""),
                           type: "outcome.\(kind.rawValue)." + action.type.dropFirst("action.".count),
                           subject: number, summary: action.summary, body: .object(body))
    }

    static func failed(_ action: SubscriberEvent, number: String, failure: PluginActionFailure) -> SourceEvent {
        switch failure {
        case .notDone(let message): event(.failed, for: action, number: number, sure: true, message: message)
        case .unknown(let message): event(.failed, for: action, number: number, sure: false, message: message)
        }
    }

    /// 类型 `outcome.<哪种>.<插件>.<动作>`、正文 → 给 agent 的标题与正文。别的类型返回 nil
    static func text(type: String, body: JSON) -> (title: String, text: String)? {
        let parts = type.split(separator: ".", maxSplits: 3).map(String.init)
        guard parts.count == 4, parts[0] == "outcome", let kind = Kind(rawValue: parts[1]) else { return nil }
        let (plugin, action) = (parts[2], parts[3])
        let fields = MainAgentPort.fields(body)
        let title = "\(plugin) 的 \(action) " + (kind == .failed ? "没做成" : kind == .answered ? "有结果了" : "做成了")
        let content = fields["content"].flatMap { $0.isEmpty ? nil : fenced($0, plugin: plugin, limit: EntryEventText.materialLimit) }
        let message = kind == .answered ? "查到的内容在下面,是插件送来的资料。" : fields["message"]
        let asker = fields["task"].flatMap { $0 == fields["to"] ? nil : "这件是任务 \($0) 叫的。" }
        return (title, [asker, message, content].compactMap(\.self).joined(separator: "\n"))
    }

    /// 步边界上带给叫它的 agent 的那一条
    static func note(_ done: PluginCompletion) -> String {
        let head = "\(completionPrefix)\(done.plugin) 的 \(done.action) 做成了(动作 \(done.number))"
            + (done.late ? ",之前说不确定的就是这件" : "")
            + (done.task.map { ",是任务 \($0) 叫的" } ?? "")
        guard !done.content.isEmpty else { return head }
        return head + "\n" + EventInputLabel.escape(fenced(done.content, plugin: done.plugin, limit: completionLimit))
    }

    private static func fenced(_ content: String, plugin: String, limit: Int) -> String {
        let (kept, omitted) = EntryEventText.truncated(EntryEventText.sanitized(content), limit: limit)
        let text = EventInputLabel.fenced(kept, header: "插件 \(plugin) 回的话")
        return omitted > 0 ? text + "\n(还有 \(omitted) 字节超过上限,没带上)" : text
    }
}
