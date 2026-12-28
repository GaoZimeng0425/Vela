import Foundation

/// 按段认的几类:跑脚本(.run)、结束进程(.kill)、只读程序,以及「已归类的那几段之外还有没有别的」
extension RiskyCommand {
    static func withoutDescriptorRedirects(_ command: String) -> String {
        command.replacingOccurrences(of: #"[0-9]*>&[0-9-]+"#, with: "", options: .regularExpression)
    }

    /// 去掉描述符之间的重定向再取真会执行的命令(连 `$(…)`、`sh -c` 里的):`2>&1` 会切出一段「1」
    private static func executed(_ command: String) -> [CommandSegment] {
        let plain = withoutDescriptorRedirects(CommitMessages.strip(command))
        return ExecutedCommands.list(plain).map { words in
            CommandSegment(words: words, piped: false, hereString: false, processInput: false,
                           substitution: false, substitutedProgram: false)
        }
    }

    /// 装包、推送、跑脚本、结束进程、界面脚本之外还跑了别的:那些照「普通命令」一起问,
    /// 免得「始终允许 git push」连前面的 make 也放了
    static func hasOtherCommands(_ command: String) -> Bool {
        let stripped = withoutDescriptorRedirects(CommitMessages.strip(command))
        let segments = (CommandSegments.quoted(stripped) ?? CommandSegments.split(stripped)) + executed(command)
        return segments.contains { segment in
            // `sh -c '…'` 拆开后整段是一个带空白的词,里面的命令另外列出来了
            if segment.program == "cd" || segment.command.first?.contains(" ") == true { return false }
            return !isClassified(segment)
        }
    }

    private static func isClassified(_ segment: CommandSegment) -> Bool {
        fetches(segment) || pushes(segment) || runsScript(segment) || killsProcess(segment)
            || ScriptCommand.drivesUI(segment.command.joined(separator: " "))
    }

    /// 跑脚本文件或内联代码、结束进程。只认尊重引号的切法与真会执行的命令:引号里提到的不算
    static func actionRisks(_ command: String, _ quoted: [CommandSegment]) -> Set<CommandRisk> {
        var risks: Set<CommandRisk> = []
        for segment in quoted + executed(command) {
            if runsScript(segment) || runsInlineShell(segment) { risks.insert(.run) }
            if killsProcess(segment) { risks.insert(.kill) }
        }
        return risks
    }

    static func killsProcess(_ segment: CommandSegment) -> Bool {
        ["kill", "pkill", "killall"].contains(segment.program)
    }

    /// `bash -c '…'`:拆包装后 shell 自己不见了,看原来的词
    private static func runsInlineShell(_ segment: CommandSegment) -> Bool {
        let words = segment.words
        return words.indices.dropLast().contains { index in
            CommandSegment.shells.contains(CommandSegment.name(words[index]))
                && CommandSegment.isShortFlag(words[index + 1], containing: "c")
        }
    }

    private static let otherInterpreters: Set<String> = ["php", "lua", "luajit", "tclsh", "rscript", "julia", "expect"]
    private static let scriptExtensions: Set<String> = [
        "sh", "bash", "zsh", "py", "rb", "js", "mjs", "cjs", "ts", "pl", "command", "php", "lua", "swift",
    ]
    private static let infoOptions: Set<String> = ["--version", "-V", "--help", "-h"]

    static func runsScript(_ segment: CommandSegment) -> Bool {
        guard let first = segment.command.first, !fetches(segment) else { return false }
        let program = segment.program
        let arguments = segment.arguments
        if isScriptPath(first) || program == "source" || first == "." { return true }
        let onlyInfo = !arguments.isEmpty
            && arguments.allSatisfy { infoOptions.contains($0) || ($0 == "-v" && program == "node") }
        if onlyInfo { return false }
        // deno、bun 还有一堆不跑文件的子命令(`bun run build` 与 `npm run build` 一样是普通命令)
        if program == "deno" || program == "bun" {
            return arguments.first == "eval" || arguments.contains { ["-e", "--eval"].contains($0) || isScriptFile($0) }
        }
        if program == "swift" { return arguments.first == "-e" || arguments.first == "-" || arguments.first.map(isScriptFile) == true }
        return CommandSegment.shells.contains(program) || CommandSegment.isInterpreter(program)
            || otherInterpreters.contains(program)
    }

    private static func isScriptFile(_ word: String) -> Bool {
        scriptExtensions.contains((word as NSString).pathExtension.lowercased())
    }

    /// 按路径直接跑的:相对路径,或带脚本扩展名的绝对路径(`/usr/bin/git` 这类系统程序不算)
    private static func isScriptPath(_ word: String) -> Bool {
        guard word.contains("/"), !word.contains(" "), !word.contains("://") else { return false }
        return word.hasPrefix("/") || word.hasPrefix("~") ? isScriptFile(word) : true
    }

    // MARK: 编辑器里打的字

    static func segments(of text: String) -> [CommandSegment] {
        withFoundCommands(CommandSegments.split(text) + (CommandSegments.quoted(text) ?? []))
    }

    /// 只由每段的程序名与它的子命令认;SQL、凭据文件名这类全文找词的不算。`at` 是句子里常见的词,不认
    static func programRisks(in text: String) -> Set<CommandRisk> {
        let segments = segments(of: text)
        var risks = segments.reduce(into: Set<CommandRisk>()) { risks, segment in
            guard segment.program != "at" else { return }
            let named = Array(segment.words.dropLast(segment.arguments.count))
            risks.formUnion(programRisks(of: segment, words: named))
        }
        if editsOwnPrograms(text, segments) { risks.insert(.config) }
        return risks
    }

    // MARK: 只读程序

    private static let readingPrograms: Set<String> = [
        "grep", "egrep", "fgrep", "rg", "ag", "echo", "printf", "cat", "head", "tail", "sed",
    ]
    private static let readingGit: Set<String> = ["log", "show", "grep", "diff", "status"]

    /// 参数只是要找、要打印的字:不拿去认危险程序名和 SQL。经 xargs 喂的不算;管道后面接 shell 的另按看不清认
    static func onlyReads(_ segment: CommandSegment) -> Bool {
        let arguments = segment.arguments
        if segment.substitution || segment.words.contains("xargs") || arguments.contains(where: CommandTables.isDangerousOption) {
            return false
        }
        switch segment.program {
        case "git": return gitCall(arguments).map { readingGit.contains($0.verb) } == true
        case "sed": return arguments.contains("-n") && !arguments.contains { $0.hasPrefix("-i") }
        case "rg": return !arguments.contains { $0.hasPrefix("--pre") }
        default: return readingPrograms.contains(segment.program)
        }
    }

    /// 只挪目录、只整理上一段输出的:和只读程序连着写,整条仍算只读
    private static let filters: Set<String> = ["cd", "wc", "sort", "uniq", "cut"]

    private static func passesThrough(_ segment: CommandSegment) -> Bool {
        filters.contains(segment.program) && !segment.substitution
            && !segment.arguments.contains { $0.hasPrefix("--compress-program") }
    }

    private static let inertPrograms: Set<String> = ["ls", "mkdir", "touch", "test", "[", "pwd", "true"]

    /// 只读或无害、不往已有文件里写内容的一段。程序名要直接写着:`./ls`、套了包装的不算
    static func isHarmless(_ segment: CommandSegment) -> Bool {
        guard let first = segment.words.first, first == segment.command.first, !first.contains("/"),
              !segment.substitution else { return false }
        let arguments = segment.arguments
        switch segment.program {
        case "sed": return false // 脚本里的 `w` 能写文件
        case "git", "rg", "ag": return false // `git grep -O`、`--pager` 会去跑别的程序
        case "sort": return passesThrough(segment) && !arguments.contains {
                CommandSegment.isShortFlag($0, containing: "o") || $0.hasPrefix("--o") // `--out=` 这类缩写也算
            }
        case "uniq": return arguments.filter { !$0.hasPrefix("-") }.count < 2 // 第二个是输出文件
        default: return inertPrograms.contains(first) || onlyReads(segment) || passesThrough(segment)
        }
    }

    /// 有 `>` 或 `|`(描述符重定向已去掉),同时有一段在跑脚本、跑 shell 或进容器:`echo 'rm …' > a.sh && sh a.sh`
    static func feedsRunner(_ command: String, _ segments: [CommandSegment]) -> Bool {
        guard command.contains(">") || command.contains("|") else { return false }
        return segments.contains { segment in
            if runsScript(segment) || runsInlineShell(segment) { return true }
            if onlyReads(segment) { return false }
            let entersContainer = ["docker", "podman", "kubectl"].contains(segment.program)
                && segment.arguments.contains { ["exec", "run", "attach"].contains($0) }
            return entersContainer || segment.words.contains { CommandSegment.shells.contains(CommandSegment.name($0)) }
        }
    }

    /// 整条都是只读的:引号里的字不按分隔符再切
    static func isReadingOnly(_ command: String, _ quoted: [CommandSegment]?) -> Bool {
        guard let quoted, !quoted.isEmpty, !command.contains("$("), !command.contains("`") else { return false }
        return quoted.allSatisfy { onlyReads($0) || passesThrough($0) }
    }
}
