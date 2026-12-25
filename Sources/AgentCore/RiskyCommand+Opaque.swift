import Foundation

/// 看不清做什么的:代码从别处来、下载了就跑、交给沙箱外的程序;以及借此操作别的应用
extension RiskyCommand {
    /// 一段自己就看得出来的
    static func isOpaque(_ segment: CommandSegment) -> Bool {
        if segment.substitutedProgram { return true }
        // 管道、进程替换、here-string 喂给 shell:看的是整段里有没有 shell(`| sudo sh`)
        let named = segment.words.first { !CommandSegment.isAssignment($0) }.map(CommandSegment.name) ?? ""
        let isShell = CommandSegment.shells.contains(named) || CommandSegment.shells.contains(segment.program)
        let sources = named == "source" || named == "."
        let interprets = CommandSegment.isInterpreter(segment.program)
        if segment.piped, isShell { return true }
        if segment.processInput, isShell || sources || interprets { return true }
        if segment.hereString, isShell { return true }
        if ["npx", "uvx", "bunx"].contains(segment.program) { return true }
        if segment.program == "pipx", segment.arguments.first == "run" { return true }
        if segment.program == "pnpm", segment.arguments.first == "dlx" { return true }
        guard segment.substitution else { return false }
        let inline = segment.arguments.contains { word in
            CommandSegment.isShortFlag(word, containing: "c") || (interprets && CommandSegment.isShortFlag(word, containing: "e"))
        }
        return inline && (isShell || interprets)
    }

    /// 只能在尊重引号的切法上认的:引号里的 `$`、`|` 不是 shell 语法(`awk '{print $1}'`、`grep "x|node"`)
    static func isUnseenProgram(_ segment: CommandSegment) -> Bool {
        if let program = segment.command.first, program.contains(where: { $0 == "$" || $0 == "`" }),
           !program.contains(" ") || program.hasPrefix("$") || program.hasPrefix("/") {
            return true
        }
        return segment.piped && CommandSegment.isInterpreter(segment.program) && readsCodeFromInput(segment.arguments)
    }

    /// 没有就地写的代码、也没给脚本文件:从管道读来的就是代码
    private static func readsCodeFromInput(_ arguments: [String]) -> Bool {
        let inline = arguments.contains { word in
            "cemp".contains { CommandSegment.isShortFlag(word, containing: $0) } || word == "--eval"
        }
        return !inline && arguments.allSatisfy { $0.hasPrefix("-") }
    }

    // MARK: 下载了就跑

    /// 同一条里下载了东西,后面又拿去跑
    static func runsDownload(_ segments: [CommandSegment]) -> Bool {
        guard let download = segments.firstIndex(where: { ["curl", "wget"].contains($0.program) }) else { return false }
        let saved = Set(segments.flatMap(savedFiles))
        return segments[(download + 1)...].contains { segment in
            let program = segment.program
            if CommandSegment.shells.contains(program) || program == "chmod" { return true }
            if saved.contains(program) || segment.command.first?.hasPrefix("./") == true { return true }
            // `| python3 -m json.tool` 这类脚本在命令里写着,下载来的只是数据
            let interprets = CommandSegment.isInterpreter(program) || ["osascript", "source", "."].contains(program)
            return interprets && !segment.arguments.contains { ["-c", "-m", "-e"].contains($0) }
        }
    }

    /// curl、wget 存下来的文件名(小写,和 `program` 一样比)
    private static func savedFiles(_ segment: CommandSegment) -> [String] {
        let isCurl = segment.program == "curl"
        guard isCurl || segment.program == "wget" else { return [] }
        let arguments = segment.arguments
        let fromAddress = arguments.filter { $0.contains("://") }.map(CommandSegment.name)
        var files = arguments.indices.filter { index in
            let word = arguments[index]
            if isCurl { return word == "--output" || (!word.hasPrefix("--") && word.hasPrefix("-") && word.hasSuffix("o")) }
            return word == "-O" || word == "--output-document"
        }.compactMap { arguments.dropFirst($0 + 1).first.map(CommandSegment.name) }
        let keepsName = isCurl
            ? arguments.contains { $0 == "--remote-name" || CommandSegment.isShortFlag($0, containing: "O") }
            : files.isEmpty
        if keepsName { files += fromAddress }
        return files
    }

    // MARK: 交给沙箱外的程序

    /// `open`、tmux、screen、docker 起的东西不在沙箱里。只在尊重引号的切法上认(路径里常有空格)
    static func launchRisks(_ segments: [CommandSegment]) -> Set<CommandRisk> {
        segments.reduce(into: []) { risks, segment in
            let arguments = segment.arguments
            switch segment.program {
            case "open": risks.formUnion(openRisks(arguments))
            case "hc": risks.insert(.opaque)
            case "screen" where arguments.contains("-X"): risks.insert(.opaque)
            case "tmux" where runsInTmux(arguments): risks.insert(.opaque)
            case "docker" where exposesHost(arguments), "podman" where exposesHost(arguments): risks.insert(.opaque)
            default: break
            }
        }
    }

    private static let runnableExtensions: Set<String> = ["app", "command", "tool", "terminal", "workflow", "pkg", "scpt"]

    private static func openRisks(_ arguments: [String]) -> Set<CommandRisk> {
        var risks: Set<CommandRisk> = []
        for word in arguments.prefix(while: { $0 != "--args" }) {
            if word.hasPrefix("-") {
                let named = CommandSegment.isShortFlag(word, containing: "a") || CommandSegment.isShortFlag(word, containing: "b")
                if named { risks.insert(.opaque) }
            } else if let colon = word.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) {
                let scheme = word[colon].dropLast().lowercased()
                if scheme == "shortcuts" { risks.insert(.ui) } else if !["http", "https"].contains(scheme) {
                    risks.insert(.opaque)
                }
            } else if runnableExtensions.contains((word as NSString).pathExtension.lowercased()) {
                risks.insert(.opaque)
            }
        }
        return risks
    }

    /// 带命令开新会话、往会话里打字
    private static func runsInTmux(_ arguments: [String]) -> Bool {
        if arguments.contains(where: { ["send-keys", "send", "run-shell", "run"].contains($0) }) { return true }
        let opening = ["new-session", "new", "new-window", "neww", "split-window", "splitw", "respawn-pane"]
        guard let start = arguments.firstIndex(where: opening.contains) else { return false }
        var rest = arguments[(start + 1)...]
        while let word = rest.first, word.hasPrefix("-") {
            rest = rest.dropFirst(["-s", "-n", "-t", "-c", "-x", "-y", "-F", "-e"].contains(word) ? 2 : 1)
        }
        return !rest.isEmpty
    }

    /// 容器能碰到本机文件
    private static func exposesHost(_ arguments: [String]) -> Bool {
        guard arguments.contains("run") else { return false }
        return arguments.contains { $0 == "--privileged" || $0.hasPrefix("-v") || $0.hasPrefix("--volume") }
    }

    // MARK: 借放开的 LaunchServices 出沙箱

    /// 直接写了 open 的整行都放开 LaunchServices:同一行还跑别的代码,或打开什么在命令里看不见
    static func borrowsLaunch(_ command: String) -> Bool {
        guard ScriptCommand.launchesApps(command) else { return false }
        // `2>&1`、`&>` 里的 `&` 不是分隔符,不抹掉会切出个叫「1」的程序
        let plain = command.replacingOccurrences(of: #"\d*[<>]&[0-9-]|&(?=>)"#, with: " ", options: .regularExpression)
        let commands = ExecutedCommands.list(plain)
        if commands.contains(where: ScriptCommand.runsOtherCode) { return true }
        // 名字从命令替换、xargs 来的
        let fed = CommandSegments.split(command).contains { segment in
            segment.program == "open" && (segment.substitution || segment.words.contains("xargs"))
        }
        return fed || commands.contains { words in
            words.first.map(CommandSegment.name) == "open" && words.dropFirst().contains(where: isExpanded)
        }
    }

    /// shell 会展开的词;网址里的 `?`、`[` 变不出应用来
    private static func isExpanded(_ word: String) -> Bool {
        let lower = word.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return false }
        return word.contains { "$`*?[".contains($0) }
    }

    // MARK: 操作别的应用

    static func drivesOtherApps(_ command: String, _ segments: [CommandSegment]) -> Bool {
        if segments.contains(where: { ["cliclick", "hs", "yabai"].contains($0.program) }) { return true }
        return command.range(of: "CGEvent|pyautogui", options: [.regularExpression, .caseInsensitive]) != nil
    }
}
