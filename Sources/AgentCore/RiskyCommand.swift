import Foundation

/// 命令踩中的危险类(ADR-0025 第 9 节第 5 条)
public enum CommandRisk: String, CaseIterable, Sendable { case delete, system, config, remote, exfil, opaque, ui }

/// 命令归类(纯函数)。挡的是误操作和直白的注入,挡不住存心绕的(ADR-0025 第 9.3 节)
public enum RiskyCommand {
    public static func risks(in command: String) -> Set<CommandRisk> {
        let stripped = CommitMessages.strip(command)
        let loose = CommandSegments.split(stripped)
        // 尊重引号的那一遍切不出来(引号没合上)就拿前一遍顶
        let quoted = CommandSegments.quoted(stripped) ?? loose
        let segments = withFoundCommands(loose + quoted)
        var risks = segments.reduce(into: Set<CommandRisk>()) { $0.formUnion(Self.risks(of: $1)) }
        risks.formUnion(launchRisks(quoted))
        if ScriptCommand.drivesUI(stripped) || drivesOtherApps(stripped, segments) { risks.insert(.ui) }
        if quoted.contains(where: isUnseenProgram) || runsDownload(loose) || borrowsLaunch(command) {
            risks.insert(.opaque)
        }
        if deletesInCode(stripped, segments) { risks.insert(.delete) }
        if editsOwnPrograms(stripped, segments) { risks.insert(.config) }
        // 密钥标记看原文:写在提交说明里的也会换成真密钥
        if command.contains("⟦secret:") { risks.insert(.exfil) }
        for inner in embeddedCommands(stripped, quoted) { risks.formUnion(Self.risks(in: inner)) }
        return risks
    }

    /// `find -exec 命令 ;` 里的命令单独当一段
    private static func withFoundCommands(_ segments: [CommandSegment]) -> [CommandSegment] {
        segments + segments.filter { $0.program == "find" }.flatMap { segment -> [CommandSegment] in
            let words = segment.arguments
            return words.indices.filter { ["-exec", "-execdir", "-ok", "-okdir"].contains(words[$0]) }.map { index in
                CommandSegment(
                    words: Array(words[(index + 1)...].prefix { $0 != ";" && $0 != "+" }), piped: false,
                    hereString: false, processInput: false, substitution: false, substitutedProgram: false
                )
            }
        }
    }

    // MARK: - 归类

    /// 在段里任何位置都算的词
    private static let strongWords: [String: CommandRisk] = [
        "rm": .delete, "rmdir": .delete, "unlink": .delete, "shred": .delete, "dd": .delete,
        "srm": .delete, "zf_rm": .delete, "sudo": .system, "doas": .system, "mkfs": .system, "eval": .opaque,
    ]

    private static func strongRisk(of word: String) -> CommandRisk? {
        let name = CommandSegment.name(word)
        if name.hasPrefix("mkfs.") { return .system }
        if name.hasPrefix("newfs") { return .delete }
        return strongWords[name]
    }

    private static let systemPrograms: Set<String> = [
        "su", "diskutil", "launchctl", "crontab", "shutdown", "reboot", "killall", "kill", "pkill", "at",
        "csrutil", "spctl", "tccutil", "networksetup", "dscl",
    ]

    private static func risks(of segment: CommandSegment) -> Set<CommandRisk> {
        var risks = Set(segment.words.compactMap(strongRisk))
        let program = segment.program
        let arguments = segment.arguments
        if systemPrograms.contains(program) { risks.insert(.system) }
        if program == "defaults", ["write", "delete", "import"].contains(defaultsCall(arguments).verb) {
            risks.insert(.system)
        }
        if ["chmod", "chown"].contains(program),
           arguments.contains(where: { $0 == "--recursive" || CommandSegment.isShortFlag($0, containing: "R") }) {
            risks.insert(.system)
        }
        if ["truncate", "trash"].contains(program) || removesByVerb(program, arguments) { risks.insert(.delete) }
        if program == "find", arguments.contains("-delete") { risks.insert(.delete) }
        if program == "rsync", arguments.contains(where: isRsyncRemoval) { risks.insert(.delete) }
        if program == "git", let risk = gitRisk(arguments) { risks.insert(risk) }
        if program == "git-filter-repo" || changesRemote(program, arguments) { risks.insert(.remote) }
        if sendsOut(segment) || segment.words.contains(where: namesCredentials) { risks.insert(.exfil) }
        if isOpaque(segment) { risks.insert(.opaque) }
        return risks
    }

    // MARK: 删除的另几种写法

    private static func isRsyncRemoval(_ word: String) -> Bool {
        word == "--del" || word.hasPrefix("--delete") || word == "--remove-source-files"
    }

    /// 这些程序后面跟的是要找、要打印的字,不是子命令;git 有自己的表
    private static let textPrograms: Set<String> = [
        "git", "echo", "printf", "grep", "egrep", "fgrep", "rg", "ag", "cat", "ls", "man", "find", "open", "cd",
        "which", "type", "test", "mkdir", "touch", "head", "tail", "less", "sed", "awk",
    ]

    /// `terraform destroy`、`docker system prune`、`brew uninstall`
    private static func removesByVerb(_ program: String, _ arguments: [String]) -> Bool {
        guard !textPrograms.contains(program) else { return false }
        let named = arguments.filter { !$0.hasPrefix("-") }.prefix(2)
        return named.contains { ["destroy", "prune", "uninstall"].contains($0.lowercased()) }
    }

    /// 解释器代码里的删除调用、SQL 里的删表删行。按整条认:切段会在括号处把代码切开
    private static func deletesInCode(_ command: String, _ segments: [CommandSegment]) -> Bool {
        let sql = #"\b(drop\s+(table|database)|delete\s+from)\b"#
        if command.range(of: sql, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        guard segments.contains(where: { CommandSegment.isInterpreter($0.program) }) else { return false }
        let calls = #"os\.(remove|unlink|rmdir)|shutil\.rmtree|\bfs(\.promises)?\.(rm|unlink)|(rm|unlink|rmdir)Sync"#
            + #"|\.unlink\(|File\.delete"#
        if command.range(of: calls, options: .regularExpression) != nil { return true }
        // 代码里起子进程跑 rm
        let spawns = #"subprocess|os\.(system|popen|exec|spawn)|\bsystem\b|\bspawn\b"#
        let removes = #"(^|["'\s;&|(\[])(/bin/)?rm(dir)?["'\s]"#
        return [spawns, removes].allSatisfy { command.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: 引号里、别处执行的命令

    private static let sshValueOptions: Set<String> = ["-i", "-p", "-o", "-l", "-L", "-R", "-D", "-J", "-F", "-b", "-c", "-m"]

    /// `ssh 主机 命令`、`sh -c '命令'`、AppleScript 的 `do shell script` 里的命令,拿出来再认一遍
    static func embeddedCommands(_ command: String, _ segments: [CommandSegment]) -> [String] {
        var found = segments.filter { $0.program == "ssh" }.compactMap { segment -> String? in
            var rest = segment.arguments[...]
            while let word = rest.first, word.hasPrefix("-") {
                rest = rest.dropFirst(sshValueOptions.contains(word) ? 2 : 1)
            }
            let remote = rest.dropFirst().joined(separator: " ")
            return remote.isEmpty ? nil : remote
        }
        // 尊重引号时 `sh -c` 的命令是一个带空白的词,解开包装后它排在最前面
        found += segments.compactMap { segment in
            segment.command.first.flatMap { $0 != segment.words.first && $0.contains(" ") ? $0 : nil }
        }
        var text = Substring(command.replacingOccurrences(of: "\\", with: ""))
        while let match = text.range(of: #"do shell script\s+"[^"]*""#, options: [.regularExpression, .caseInsensitive]) {
            let script = text[match].drop { $0 != "\"" }.dropFirst().dropLast()
            if !script.isEmpty { found.append(String(script)) }
            text = text[match.upperBound...]
        }
        return found
    }

    // MARK: git

    /// 这些子命令里的 `-f`、`-d` 另有意思,丢不掉东西
    private static let gitHarmless: Set<String> = [
        "log", "diff", "show", "grep", "status", "ls-files", "ls-remote", "rev-parse", "blame", "add", "commit", "config",
    ]
    private static let gitValueOptions: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace"]

    private static func gitRisk(_ arguments: [String]) -> CommandRisk? {
        var rest = arguments[...]
        while let word = rest.first, word.hasPrefix("-") {
            rest = rest.dropFirst(gitValueOptions.contains(word) ? 2 : 1)
        }
        guard let subcommand = rest.first?.lowercased(), !gitHarmless.contains(subcommand) else { return nil }
        let tail = Array(rest.dropFirst())
        switch subcommand {
        case "filter-branch", "filter-repo": return .remote // 改写历史,接着就是强推
        case "checkout": return discardsCheckout(tail) ? .delete : nil
        case "switch": return forces(tail) || tail.contains("--discard-changes") ? .delete : nil
        default:
            guard ScriptHead.discardsWork("git", subcommand, tail) else { return nil }
            return subcommand == "push" ? .remote : .delete
        }
    }

    /// 切分支不算;`checkout .`、`-- 文件`、`-f` 才丢东西
    private static func discardsCheckout(_ words: [String]) -> Bool {
        if forces(words) || words.contains(where: { [".", "./", ":/", "--ours", "--theirs"].contains($0) }) { return true }
        guard let separator = words.firstIndex(of: "--") else { return false }
        return separator < words.count - 1
    }

    private static func forces(_ words: [String]) -> Bool {
        words.contains { $0 == "--force" || CommandSegment.isShortFlag($0, containing: "f") }
    }
}
