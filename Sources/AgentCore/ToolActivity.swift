import Foundation
import SessionCore

/// 一步走到哪了。行首的动作照它写(正在执行、已执行、执行失败、未执行);行尾只在没做成时留红叉、没找到时写「无结果」
public enum ToolPhase: Sendable, Equatable {
    case running
    case done
    /// 只读的查找命令没找到东西(grep、rg 这时也退出 1):不是出错
    case noMatch
    case failed
    /// 执行前就被拦下,没有真的跑过
    case refused
}

/// 一次工具调用给人看的说法:动作、这一步的说明、走到哪了。对话窗口的工具行、任务卡的步骤行、手机上的两处都从这里取,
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
        "web_search": ("搜索网页", ["query"]),
        "web_fetch": ("读网页", ["url"]),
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
        noticeStep: ("捎话", ["notice"]),
        "stop_task": ("停止任务", ["task_id"]),
        waitStep: ("在等", []),
        "search_history": ("翻记录", ["query", "kind", "entry", "task_id", "from"]),
        "edit_memory": ("改记忆", ["line", "old", "version"]),
        "save_note": ("记下", ["text", "delete"]), // 已退役,旧对话里还有
        "load_skill": ("读技能", ["name"]),
        ToolLoading.toolName: ("加载工具", ["names"]),
        EventTools.send: ("发事件", []),
        EventTools.list: ("查事件", ["plugin"]),
        EventTools.status: ("查插件", ["plugin"]),
        "schedule_create": ("建定时", ["title", "name"]),
        "schedule_list": ("查定时", []),
        "schedule_view": ("看定时", ["name"]),
        "schedule_edit": ("改定时", ["title", "name"]),
        "ask_user": ("问用户", ["question"]),
        // 外部编码 agent 的步骤(ADR-0072);跑命令的记成 run_script
        "read_file": ("读文件", ["path"]),
        "edit_file": ("改文件", ["path"]),
        "delete_file": ("删文件", ["path"]),
        "move_file": ("移动文件", ["path"]),
        "search_files": ("搜文件", ["query"]),
        "external_tool": ("调用工具", ["title"]),
    ]

    /// 动作按走到哪了变形时用的动词,只列与动作名不同的
    private static let verbs = ["run_script": "执行", "run_shortcut": "运行快捷指令"]

    /// 认不出的工具按这个次序找目标(DSH 的 LIVE_TOOL_DETAIL_KEYS,去掉说不清在做什么的 action、status)
    private static let otherTargets = ["title", "objective", "task", "task_name", "name", "question", "prompt", "message", "command", "cmd",
                                       "query", "pattern", "url", "uri", "file_path", "file", "path", "text", "target"]

    /// 捎话与派活是同一个工具,给人看时分开叫;这个名字只用于展示,模型与会话记录里仍是工具原名
    public static let noticeStep = "dispatch_task.notice"

    /// 干活 Agent 说完了、在等派出去的回来时记的那一步(ADR-0044)。只用于展示:事件里记的是派活工具,调用 id 以 `waitCallPrefix` 开头
    public static let waitStep = "dispatch_task.wait"
    public static let waitCallPrefix = "wait-"

    /// 展示用的工具名:捎话那种调用换成 `noticeStep`。分法与工具自己一致——有 task_id 的才是捎话,派活多填了 notice 的还是派活
    public static func name(of call: ToolCall) -> String {
        if call.name == EventTools.send, let event = PluginEvent(call: call) { return sentPrefix + event.name }
        return call.name == "dispatch_task" && text(call, ["task_id"]) != nil && text(call, ["notice"]) != nil ? noticeStep : call.name
    }

    /// 发给插件的事在展示用的工具名里写成 `send_event/<插件>.<动作>`:给人看的是「插件 / 动作」,不是工具名
    private static let sentPrefix = EventTools.send + "/"

    /// 发事件的调用换成「那个动作、那几个参数」来看;别的原样
    private static func unwrapped(_ call: ToolCall) -> ToolCall {
        let shown = name(of: call)
        guard shown.hasPrefix(sentPrefix) else { return call }
        return ToolCall(id: call.id, name: shown, arguments: (try? PluginEvent.arguments(of: call).get()) ?? .object([:]))
    }

    /// 动作名
    public static func action(of toolName: String) -> String { known[toolName]?.action ?? otherAction }

    /// 行首的动作:「正在执行」「已执行」「执行失败」「未执行」,别的工具同一规律。认不出的(多半是 MCP)是「已调用 server / 工具」。
    /// 被拦下的一律「未执行」加动作,只有跑命令不必再说一遍「执行」
    public static func phrase(of toolName: String, _ phase: ToolPhase) -> String {
        if toolName == waitStep { return action(of: toolName) } // 不是一个做完的动作,不写「已」
        let verb = known[toolName].map { verbs[toolName] ?? $0.action } ?? "调用"
        let label = fallback(toolName: toolName)
        let target = label.isEmpty ? "" : " \(label)"
        switch phase {
        case .running: return "正在\(verb)\(target)"
        case .done, .noMatch: return "已\(verb)\(target)"
        case .failed: return "\(verb)失败\(target)"
        case .refused: return toolName == scriptTool ? refused : "\(refused) \(verb)\(target)"
        }
    }

    /// 只读的查找命令没找到东西时的一句话结果,也是行尾写的字
    public static let noMatch = "无结果"
    /// 执行前就被拦下的,一句话结果都以它开头
    public static let refused = "未执行"
    private static let scriptTool = "run_script"

    /// 走完的一步,按记下的成没成与一句话结果认出走到哪了(事件库与看板只记这两样)
    public static func phase(ok: Bool, note: String) -> ToolPhase {
        if ok { return note == noMatch ? .noMatch : .done }
        return isRefusal(note) ? .refused : .failed
    }

    /// 自己写着没执行的:循环与挂钩拦下的、用户拒绝放行的(循环补的那句与任务收尾时看板写的那句)
    private static func isRefusal(_ text: String) -> Bool {
        [refused, LoopAborted.deniedReason, "已取消:\(LoopAborted.deniedReason)"].contains { text.hasPrefix($0) }
    }

    /// 这一步的说明,原文(没并行、没截短):模型写的描述 → 命令或目标 → 工具名
    public static func detail(of call: ToolCall) -> String {
        let call = unwrapped(call)
        return text(call, [descriptionKey]) ?? target(of: call) ?? fallback(toolName: name(of: call))
    }

    /// 没有说明时写的工具名:认得的工具动作名已经说清了,不露内部名;认不出的写「server / 工具」或工具名
    public static func fallback(toolName: String) -> String {
        guard known[toolName] == nil else { return "" }
        if toolName.hasPrefix(sentPrefix), let event = PluginEvent(String(toolName.dropFirst(sentPrefix.count))) {
            return "\(event.plugin) / \(event.action)"
        }
        return MCPToolName.split(toolName).map { "\($0.server) / \($0.tool)" } ?? toolName
    }

    /// 并成一行再截短:空白与换行并成一个空格,连省略号最多 `detailLimit` 字。要抹密钥的先抹再来,截断处的半截密钥认不出来
    public static func line(_ text: String) -> String {
        let folded = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return folded.count > detailLimit ? folded.prefix(detailLimit - 1) + "…" : folded
    }

    /// 点开一步先看到的:真实命令;MCP 是参数原文;别的工具是它的目标。没有可写的为 nil
    public static func input(of call: ToolCall) -> String? {
        let call = unwrapped(call)
        if call.name == "run_script" { return ScriptCommand.text(of: call).map { "$ \($0)" } }
        if known[name(of: call)] != nil { return target(of: call, wholePath: true) }
        guard case .object(let arguments) = call.arguments, !arguments.isEmpty else { return nil }
        return call.arguments.prettyEncoded()
    }

    /// 成没成,与一句话结果(`phase` 照这两样认)。命令跑完了、退出码却不是 0 的也算没成(工具自己报的是「跑完了」,退出码留给模型判断);
    /// 只有只读的查找命令退出 1 又没有任何输出是「无结果」。`rejected`:放行规则当场拒的,命令没有跑过
    public static func outcome(of call: ToolCall, _ result: ToolResult, rejected: Bool = false) -> (ok: Bool, note: String) {
        let lines = result.detail.split(whereSeparator: \.isNewline)
        let first = lines.first.map(String.init) ?? ""
        guard result.ok else {
            guard rejected || result.effect == .refused || isRefusal(first) else { return (false, line("失败:" + first)) }
            return (false, line(first.hasPrefix(refused) ? first : "\(refused):\(first)"))
        }
        guard exitingTools.contains(call.name), let code = ScriptExit.code(in: result.detail), code != 0 else { return (true, line(first)) }
        if code == 1, lines.dropFirst().elementsEqual([Substring(ScriptExit.noOutput)]),
           let command = ScriptCommand.text(of: call), SearchCommand.matches(command) {
            return (true, noMatch)
        }
        let output = lines.dropFirst().last { !$0.allSatisfy(\.isWhitespace) && !$0.hasPrefix("(") }
        return (false, line([ScriptExit.line(code), output.map(String.init)].compactMap { $0 }.joined(separator: ":")))
    }

    /// 结果第一行写退出码的工具
    private static let exitingTools: Set<String> = ["run_script", "wait_script"]

    /// 命令或目标。图片只写文件名(`wholePath` 时写全)
    private static func target(of call: ToolCall, wholePath: Bool = false) -> String? {
        let found = text(call, known[name(of: call)]?.targets ?? otherTargets)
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

    /// 命令什么都没输出时,退出码下面写的那一行
    public static let noOutput = "(无输出)"

    public static func line(_ code: Int32) -> String { "\(prefix)\(code)" }

    /// 第一行正好是「退出码 N」时的 N
    public static func code(in detail: String) -> Int32? {
        let first = detail.prefix { !$0.isNewline }
        guard first.hasPrefix(prefix) else { return nil }
        return Int32(first.dropFirst(prefix.count))
    }
}

/// 一条命令是不是只读的查找(rg、grep 这类):没找到时它们也退出 1。判不准的一律不算,照失败写。
/// 认一条命令,或几条用管道接起来、最后一条是查找的;前面几条也得只读,报错还不能藏起来。别的拼接、写文件、命令替换都不认
enum SearchCommand {
    private struct Stage {
        var words: [String] = []
        /// 带着 `2>/dev/null`:报错看不见
        var hidesErrors = false
    }

    private static let searchers: Set<String> = ["rg", "grep", "egrep", "fgrep", "zgrep", "ag", "ack"]
    private static let readers: Set<String> = ["ls", "cat", "find", "head", "tail", "cut", "tr", "echo", "printf", "ps", "mdfind"]

    static func matches(_ command: String) -> Bool {
        guard let stages = stages(of: command), let last = stages.last, searches(last) else { return false }
        return stages.dropLast().allSatisfy { !$0.hidesErrors && (searches($0) || onlyReads($0)) }
    }

    private static func program(_ stage: Stage) -> String { stage.words.first.map { ($0 as NSString).lastPathComponent } ?? "" }

    private static func searches(_ stage: Stage) -> Bool {
        if program(stage) == "git" { return stage.words.count > 2 && stage.words[1] == "grep" }
        return stage.words.count > 1 && searchers.contains(program(stage))
    }

    /// find 带上 `-delete`、`-exec`、`-fprint` 这些就不是只读的了
    private static func onlyReads(_ stage: Stage) -> Bool {
        readers.contains(program(stage)) && !stage.words.contains { CommandTables.dangerousOptions.contains($0) || $0.hasPrefix("-fprint") || $0 == "-fls" }
    }

    /// 按管道切成几段、每段切成词;带别的 shell 写法的(`;` `&` 换行、括号、重定向、命令替换)返回 nil。
    /// 重定向里只放过 `2>/dev/null` 与 `2>&1`:查找时常带,不写文件
    private static func stages(of command: String) -> [Stage]? {
        var stages = [Stage()]
        var word: String?
        var quote: Character?
        var rest = Substring(command)
        func close() {
            if let word { stages[stages.count - 1].words.append(word) }
            word = nil
        }
        while let character = rest.popFirst() {
            if character == "`" && quote != "'" || character == "$" && quote != "'" && rest.first == "(" { return nil }
            if character == "\\", quote != "'" {
                guard let next = rest.popFirst(), !next.isNewline else { return nil }
                word = (word ?? "") + String(next)
            } else if let open = quote {
                if character == open { quote = nil } else { word?.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
                word = word ?? ""
            } else if character == " " || character == "\t" {
                close()
            } else if character == "|" {
                guard rest.first != "|", rest.first != "&" else { return nil }
                close()
                stages.append(Stage())
            } else if character == ">", word == "2", let harmless = ["/dev/null", "&1"].first(where: { rest.hasPrefix($0) }) {
                rest = rest.dropFirst(harmless.count)
                guard rest.first.map({ $0 == " " || $0 == "|" }) ?? true else { return nil }
                word = nil
                if harmless != "&1" { stages[stages.count - 1].hidesErrors = true }
            } else if character.isNewline || ";&()<>".contains(character) {
                return nil
            } else {
                word = (word ?? "") + String(character)
            }
        }
        guard quote == nil else { return nil }
        close()
        return stages
    }
}
