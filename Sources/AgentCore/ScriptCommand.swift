import Foundation

/// run_script 的命令:门控与工具共用一套解析(去首尾空白),并保证放行面板能完整、如实地展示它。
public enum ScriptCommand {
    /// 放行卡上放得下的字数上限(更长的拆成几条,或写进脚本文件再跑);MCP 工具的参数用的也是这一个数。
    /// 卡上完整显示、不截断:命令块高过一定高度就在块里滚(StatusSurface 的 GateCardParts)
    public static let maxCharacters = 2_000
    public static let maxLines = 40

    /// 调用里的命令(去首尾空白;缺省 / 全空白 = nil)。
    public static func text(of call: ToolCall) -> String? {
        let command = call.string("command")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return command.isEmpty ? nil : command
    }

    /// 会不会对前台界面动手:命令里以独立命令词出现 osascript(AppleScript / JXA)、automator(工作流),
    /// 或 `shortcuts run`(快捷指令,与 run_shortcut 同理)——含路径前缀、管道或分号之后;
    /// 或直接跑 .scpt / .scptd / .applescript 脚本文件。只认这些,普通命令不切前台。
    /// 不认(已知漏网,模型要动界面应该用 run_shortcut / 按键等工具):`open x.workflow`、`open shortcuts://…`
    /// 这类经 open 转手的——open 本身太常见,按它切前台会误伤普通命令
    public static func drivesUI(_ command: String) -> Bool {
        let patterns = [
            #"(^|[\s;&|<>(`$/"'])(osascript|automator)([\s;&|<>)"'`]|$)"#,
            #"(^|[\s;&|<>(`$/"'])shortcuts\s+run([\s;&|<>)"'`]|$)"#,
            #"\.(scpt|scptd|applescript)([\s;&|<>)"'`]|$)"#,
        ]
        return patterns.contains { command.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// 这条命令要不要先把目标应用切到前台(ADR-0015 第 6 条):会动界面,且是界面脚本(System Events、按键、界面点击),
    /// 会自己抢前台,或脚本内容在命令里看不见。内联的、只问应用要数据的 AppleScript 不算;拿不准算「要」
    public static func needsForeground(_ command: String) -> Bool {
        guard drivesUI(command) else { return false }
        func matches(_ pattern: String) -> Bool {
            command.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        // activate / reopen / frontmost:脚本自己就会抢前台;run script / load script / ObjC 桥:实际做什么看不见
        let interfaceScript = #"system\s*events|keystroke|key\s*code|\bclick\b|axpress|perform\s*action"#
            + #"|\b(activate|reopen|frontmost)\b|run\s+script|load\s+script|cgevent|objc\.import"#
        let unseenFile = #"(^|[\s;&|(`$/"'])automator([\s;&|)"'`]|$)|\.(scpt|scptd|applescript|js)([\s;&|)"'`]|$)"#
        if matches(interfaceScript) || matches(unseenFile) { return true }
        return hasUnseenOsascript(command)
    }

    /// 有没有哪一处 osascript 的脚本在命令里看不全:既不在 `-e` 里也不在就地的 heredoc / here-string 里
    /// (文件、管道、重定向进来的),或那些内容里有 shell 会展开的 `$`、反引号
    private static func hasUnseenOsascript(_ command: String) -> Bool {
        var rest = Substring(command)
        let word = #"(^|(?<=[\s;&|(`$/"']))osascript(?=[\s;&|)"'`<>]|$)"#
        while let found = rest.range(of: word, options: [.regularExpression, .caseInsensitive]) {
            rest = rest[found.upperBound...]
            if rest.contains(where: { $0 == "$" || $0 == "`" }) { return true }
            // 只看到这一条简单命令为止:到下一个分隔符或换行
            if !hasInlineScript(String(rest.prefix { !";&|\n".contains($0) })) { return true }
        }
        return false
    }

    /// 参数里先出现 `-e` 或 `<<` 才算内联;先出现别的位置参数就是脚本文件(后面的 `-e` 只是传给它的参数)
    private static func hasInlineScript(_ arguments: String) -> Bool {
        let pattern = #""(\\.|[^"\\])*"|'[^']*'|[^\s"']+"#
        var rest = Substring(arguments)
        var isValue = false
        while let found = rest.range(of: pattern, options: .regularExpression) {
            let token = rest[found]
            rest = rest[found.upperBound...]
            if isValue {
                isValue = false
            } else if token.hasPrefix("-e") || token.hasPrefix("<<") {
                return true
            } else if token == "-l" || token == "-s" {
                isValue = true
            } else if !token.hasPrefix("-") {
                return false
            }
        }
        return false
    }

    /// 命令里有没有不带 `-g` 的 `open`:它会把应用带到眼前,归前台规则管(ADR-0025 第 9 节第 7 条)。
    /// 不并进 needsForeground——那一条 `run_script` 执行时也在用
    public static func opensInFront(_ command: String) -> Bool {
        ExecutedCommands.list(command).contains { words in
            let program = words.first.map(CommandSegment.name) ?? ""
            let arguments = words.dropFirst()
            switch program {
            case "open":
                return !arguments.prefix { $0 != "--args" }.contains { word in
                    word == "--background" || word.range(of: #"^-[A-Za-z]*g[A-Za-z]*$"#, options: .regularExpression) != nil
                }
            case "gh": return arguments.contains("--web")
            // 给了要打开的东西才开窗口;装插件之类的不算
            case "code", "cursor":
                return arguments.contains { !$0.hasPrefix("-") } && !arguments.contains { $0.contains("-extension") }
            default:
                return program.hasPrefix("python") && zip(arguments, arguments.dropFirst()).contains { $0 == ("-m", "webbrowser") }
            }
        }
    }

    /// 除了打开东西,这一条是不是还跑别处的代码:脚本文件、解释器跑文件、构建
    static func runsOtherCode(_ words: [String]) -> Bool {
        guard let first = words.first else { return false }
        let program = CommandSegment.name(first)
        let arguments = words.dropFirst()
        if builders.contains(program) { return true }
        if let verbs = buildVerbs[program], arguments.contains(where: verbs.contains) { return true }
        if CommandSegment.shells.contains(program) || ["source", ".", "swift"].contains(program) {
            return arguments.contains { !$0.hasPrefix("-") && !$0.contains(">") }
        }
        if CommandSegment.isInterpreter(program) {
            // 就地写的代码、`-m 模块` 不算跑文件
            let file = arguments.first { ["-c", "-e", "-p", "-m", "--eval"].contains($0) || !($0.hasPrefix("-") || $0.contains(">")) }
            return file.map { !$0.hasPrefix("-") } == true
        }
        return first.contains("/") && !readers.contains(program) && !launchers.contains(program)
    }

    private static let launchers: Set<String> = ["open", "osascript", "automator", "shortcuts", "gh", "code", "cursor"]
    private static let builders: Set<String> = [
        "make", "gmake", "just", "rake", "ninja", "cmake", "xcodebuild", "mvn", "gradle", "tox", "pytest",
    ]
    private static let packageVerbs: Set<String> = ["run", "run-script", "test", "start", "build", "install", "ci", "exec", "i"]
    private static let buildVerbs: [String: Set<String>] = [
        "npm": packageVerbs, "pnpm": packageVerbs, "yarn": packageVerbs, "bun": packageVerbs,
        "cargo": ["build", "run", "test", "bench"], "go": ["build", "run", "test", "generate"],
    ]

    /// 命令里有没有直接写着要打开应用、网页(带不带 `-g` 都算),或跑界面脚本(目标应用没开着要先拉起来):
    /// 这样的走过了审批,沙箱不拦 LaunchServices
    public static func launchesApps(_ command: String) -> Bool {
        opensInFront(command) || (drivesUI(command) && runsInterfaceScript(command))
            || ExecutedCommands.list(command).contains { $0.first.map(CommandSegment.name) == "open" }
    }

    /// 只拿别人的名字当文字看的程序:参数里出现 osascript 不等于要跑它
    private static let readers: Set<String> = [
        "rg", "grep", "egrep", "fgrep", "ag", "cat", "head", "tail", "less", "ls", "echo", "printf", "wc", "git", "man",
        "which", "type", "mdfind", "find", "sort", "uniq", "diff", "file", "stat", "rm", "cp", "mv", "mkdir", "touch", "chmod", "sed",
    ]

    /// 门控与工具认「这条脚本要不要前台」的那一处:`needsForeground` 认字面,提到就算;
    /// 这里再看一眼是不是真要跑(`rg osascript` 不算)。拿不准算要
    public static func usesForeground(_ command: String) -> Bool {
        needsForeground(command) && runsInterfaceScript(command)
    }

    /// 只读名单里「会替人跑程序」的参数:带上了就不再当文字看
    private static let runnerOptions: [String: Set<String>] = [
        "git": ["-c", "--exec", "-x", "run", "foreach"], "find": ["-exec", "-execdir", "-ok", "-okdir"],
        "rg": ["--pre"], "man": ["-P"],
    ]

    private static func onlyReads(_ words: [String]) -> Bool {
        let program = words.first.map(CommandSegment.name) ?? ""
        guard readers.contains(program) else { return false }
        let options = runnerOptions[program] ?? []
        return !words.dropFirst().contains { word in
            options.contains(String(word.prefix { $0 != "=" })) || (program == "man" && word.hasPrefix("-P"))
        }
    }

    /// 能把文件或喂进来的字当代码跑的:shell、解释器、按路径起的程序
    private static func mayRunWrittenCode(_ words: [String]) -> Bool {
        let first = words.first ?? ""
        let program = CommandSegment.name(first)
        return CommandSegment.shells.contains(program) || CommandSegment.isInterpreter(program)
            || ["source", "."].contains(program) || (first.contains("/") && !readers.contains(program))
    }

    /// 界面脚本是真要跑,还是只提到了名字
    private static func runsInterfaceScript(_ command: String) -> Bool {
        // 引号切不齐(`$'a\'b'` 之类),下面的切法就不可信
        if !ShellWords.commands(in: CommitMessages.strip(command)).closed { return true }
        let commands = ExecutedCommands.list(command)
        // 写进文件再跑、heredoc 喂给解释器:提到的名字可能就是要跑的
        let writes = command.contains("<<") || command.contains(">")
            || commands.contains { $0.first.map(CommandSegment.name) == "tee" }
        if writes, commands.contains(where: mayRunWrittenCode) { return true }
        return commands.contains { words in
            let program = words.first.map(CommandSegment.name) ?? ""
            // 程序名是变量拼的;或 shell 从管道、重定向读脚本
            if program.contains("$") { return true }
            if CommandSegment.shells.contains(program), words.dropFirst().allSatisfy({ $0.hasPrefix("-") }) { return true }
            if onlyReads(words) { return false }
            return drivesUI(words.joined(separator: " "))
        }
    }

    /// 有没有不可见字符(与长度无关的那一半 `undisplayableReason`)
    static func hasHiddenCharacters(_ command: String) -> Bool {
        command.unicodeScalars.contains(where: isHidden)
    }

    /// 放不下的只留开头并注明
    static func cardExcerpt(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard text.count > maxCharacters || lines.count > maxLines else { return text }
        let head = String(lines.prefix(maxLines - 1).joined(separator: "\n").prefix(maxCharacters))
        return head + "\n(只显示开头,共 \(text.count) 字)"
    }

    /// 是不是一条普通命令:run_script、写了命令、认不出会动界面。认不出不等于不会(如 `open -a`),
    /// 所以排在它后面的会改屏幕的动作要等下一步(`CallRule`)
    static func isPlain(_ call: ToolCall) -> Bool {
        guard call.name == "run_script", let command = text(of: call) else { return false }
        return !drivesUI(command)
    }

    /// 不能放行的原因(nil = 可以展示给用户放行)。
    /// 不可见 / 双向控制字符能让面板上看到的与实际执行的不一致,一律拒绝。
    public static func undisplayableReason(_ command: String) -> String? {
        if command.count > maxCharacters {
            return "命令太长(\(command.count) 字,上限 \(maxCharacters)),放行面板无法完整展示;请拆成几条,或写进脚本文件再执行"
        }
        if command.split(separator: "\n", omittingEmptySubsequences: false).count > maxLines {
            return "命令超过 \(maxLines) 行,放行面板无法完整展示;请写进脚本文件再执行"
        }
        if command.unicodeScalars.contains(where: isHidden) {
            return "命令里有不可见或双向控制字符,面板显示会与实际执行不一致,已拒绝"
        }
        return nil
    }

    /// 格式字符(零宽、双向覆盖等)与除换行 / 制表外的控制字符。
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format: return true
        case .control: return scalar != "\n" && scalar != "\t"
        default: return false
        }
    }
}
