import Foundation
import SessionCore

/// 一次工具调用给人看的说法:动作名、这一步的说明、成没成。对话窗口的工具行、任务卡的步骤行、手机上的两处都从这里取,
/// 不各写一份。取法照 DSH 的 process-activity(先模型写的描述,再看做什么的那个参数,都没有才用工具名)与
/// ZCode 的 tool-display-rendering(描述代替命令当标题,真实命令点开看)
public enum ToolActivity {
    /// 说明与一句话结果最多这么多字(连省略号)
    public static let detailLimit = 200
    /// 认不出的工具(多半是 MCP)的动作名
    public static let otherAction = "调用工具"
    /// 描述这个参数的名字:只是模型的说法,放行只认真实命令
    public static let descriptionKey = "description"

    /// 工具名 → 动作名与写目标的参数(按先后取第一个有字的)。目标是内部编号(控件的 ref)的不列:写出来也看不懂
    private static let known: [String: (action: String, targets: [String])] = [
        "run_script": ("终端", ["command"]),
        "wait_script": ("等后台命令", ["job"]),
        "stop_script": ("停后台命令", ["job"]),
        "look": ("看屏幕", ["question"]),
        "read_image": ("看图片", ["file"]),
        "list_apps": ("查应用", ["query"]),
        "open_app": ("打开应用", ["name"]),
        "quit_app": ("退出应用", ["name"]),
        "find_control": ("找控件", ["query"]),
        "click": ("点击", []),
        "type_text": ("打字", ["text"]),
        "press_key": ("按键", ["key"]),
        "scroll": ("滚动", []),
        "run_shortcut": ("快捷指令", ["name"]),
        "dispatch_task": ("派活", ["instruction"]),
        "stop_task": ("停止任务", ["task_id"]),
        "search_history": ("翻记录", ["query", "entry", "task_id", "from"]),
        "save_note": ("记下", ["text", "delete"]),
        "load_skill": ("读技能", ["name"]),
    ]

    /// 认不出的工具按这个次序找目标(DSH 的 LIVE_TOOL_DETAIL_KEYS,去掉说不清在做什么的 action、status)
    private static let otherTargets = ["title", "objective", "task", "task_name", "name", "question", "prompt", "message", "command", "cmd",
                                       "query", "pattern", "url", "uri", "file_path", "file", "path", "text", "target"]

    /// 动作名
    public static func action(of toolName: String) -> String { known[toolName]?.action ?? otherAction }

    /// 这一步的说明,原文(没并行、没截短):模型写的描述 → 命令或目标 → 工具名
    public static func detail(of call: ToolCall) -> String {
        text(call, [descriptionKey]) ?? target(of: call) ?? fallback(toolName: call.name)
    }

    /// 没有说明时写的工具名:认得的工具动作名已经说清了,不露内部名;认不出的写「server / 工具」或工具名
    public static func fallback(toolName: String) -> String {
        guard known[toolName] == nil else { return "" }
        return MCPToolName.split(toolName).map { "\($0.server) / \($0.tool)" } ?? toolName
    }

    /// 并成一行再截短:空白与换行并成一个空格,连省略号最多 `detailLimit` 字。要抹密钥的先抹再来,截断处的半截密钥认不出来
    public static func line(_ text: String) -> String {
        let folded = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return folded.count > detailLimit ? folded.prefix(detailLimit - 1) + "…" : folded
    }

    /// 点开一步先看到的:真实命令;MCP 是参数原文;别的工具是它的目标。没有可写的为 nil
    public static func input(of call: ToolCall) -> String? {
        if call.name == "run_script" { return ScriptCommand.text(of: call).map { "$ \($0)" } }
        if known[call.name] != nil { return target(of: call, wholePath: true) }
        guard case .object(let arguments) = call.arguments, !arguments.isEmpty else { return nil }
        return call.arguments.prettyEncoded()
    }

    /// 成没成,与一句话结果。命令跑完了、退出码却不是 0 的也算没成(工具自己报的是「跑完了」,退出码留给模型判断)
    public static func outcome(of toolName: String, _ result: ToolResult) -> (ok: Bool, note: String) {
        let first = result.detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard result.ok else {
            // 执行前拦下的,结果自己以「未执行」开头,不再叠一个「失败」
            return (false, line(first.hasPrefix("未执行") ? first : "失败:" + first))
        }
        guard exitingTools.contains(toolName), let code = ScriptExit.code(in: result.detail), code != 0 else { return (true, line(first)) }
        let output = result.detail.split(whereSeparator: \.isNewline).dropFirst()
            .last { !$0.allSatisfy(\.isWhitespace) && !$0.hasPrefix("(") }
        return (false, line([ScriptExit.line(code), output.map(String.init)].compactMap { $0 }.joined(separator: ":")))
    }

    /// 结果第一行写退出码的工具
    private static let exitingTools: Set<String> = ["run_script", "wait_script"]

    /// 命令或目标。图片只写文件名(`wholePath` 时写全)
    private static func target(of call: ToolCall, wholePath: Bool = false) -> String? {
        let found = text(call, known[call.name]?.targets ?? otherTargets)
        guard call.name == "read_image", !wholePath else { return found }
        return found.map { ($0 as NSString).lastPathComponent }
    }

    private static func text(_ call: ToolCall, _ keys: [String]) -> String? {
        keys.lazy.compactMap { call.string($0)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }
}

/// 命令的退出码在工具结果里的写法:第一行「退出码 N」。写的一方(run_script、wait_script)与认的一方共用
public enum ScriptExit {
    private static let prefix = "退出码 "

    public static func line(_ code: Int32) -> String { "\(prefix)\(code)" }

    /// 第一行正好是「退出码 N」时的 N
    public static func code(in detail: String) -> Int32? {
        let first = detail.prefix { !$0.isNewline }
        guard first.hasPrefix(prefix) else { return nil }
        return Int32(first.dropFirst(prefix.count))
    }
}
