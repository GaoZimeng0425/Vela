import ACPClient
import AgentCore
import Foundation
import SessionCore

/// 外部 agent 的一次工具调用记成 Vela 的哪一种(ADR-0072)。工具名只取自己这几个固定的:
/// 对方给的标题只进参数,不当工具名——界面与门控都按名字认东西
extension ACPToolCall {
    /// 输入到了没有:有的 agent 先报一条空的、或只写了在哪个目录跑的,内容随后才来
    var hasInput: Bool {
        if kind == "execute" { return command != nil }
        return if case .object(let fields)? = input { !fields.isEmpty } else { input != nil }
    }

    func recorded(id callID: String) -> ToolCall {
        let label = title ?? kind ?? "没写是什么"
        let place = paths.isEmpty ? label : paths.joined(separator: "\n")
        let (name, arguments): (String, [String: String]) = switch kind {
        case "execute": ("run_script", command.map { ["command": $0, ToolActivity.descriptionKey: label == $0 ? "" : label] } ?? ["command": label])
        case "read": ("read_file", ["path": place])
        case "edit": ("edit_file", ["path": place])
        case "delete": ("delete_file", ["path": place])
        case "move": ("move_file", ["path": place])
        case "search": ("search_files", ["query": input?["pattern"]?.stringValue ?? input?["query"]?.stringValue ?? label])
        case "fetch": ("web_fetch", ["url": input?["url"]?.stringValue ?? label])
        default: ("external_tool", ["title": label])
        }
        return ToolCall(id: callID, name: name, arguments: .object(arguments.filter { !$0.value.isEmpty }.mapValues { .string($0) }))
    }

    /// 输出很长的(整份文件)只留两头
    private static let outputLimit = 20_000

    /// `ended`:这一轮收场时它还没做完
    func recordedResult(ended: Bool = false) -> ToolResult {
        let text = output ?? ""
        let shown = text.count <= Self.outputLimit ? text
            : text.prefix(Self.outputLimit / 2) + "\n…(中间略去 \(text.count - Self.outputLimit) 字)…\n" + text.suffix(Self.outputLimit / 2)
        if status == .completed { return .success(shown.isEmpty ? "做完了,它没给输出" : shown) }
        return .failure(shown.isEmpty ? (ended ? "没做完,这一轮就收场了" : "没做成,它没说原因") : shown)
    }
}
