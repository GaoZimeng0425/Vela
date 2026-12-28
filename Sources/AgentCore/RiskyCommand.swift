import Foundation

/// 命令踩中的类(ADR-0025 第 9 节)。一类都没踩的是普通命令
public enum CommandRisk: String, CaseIterable, Sendable {
    case delete, system, config, remote, exfil, opaque, send, pay, ui, fetch, push, run, kill

    /// 高危:每次都问,没有「始终允许」
    public var isHighRisk: Bool {
        switch self {
        case .delete, .system, .config, .remote, .exfil, .opaque, .send, .pay: true
        case .ui, .fetch, .push, .run, .kill: false
        }
    }
}

/// 命令归类(纯函数)。挡的是误操作和直白的注入,挡不住存心绕的(ADR-0025 第 9.3 节)
public enum RiskyCommand {
    public static func risks(in command: String) -> Set<CommandRisk> {
        let body = DocumentBodies.strip(command)
        var risks = classify(body)
        let expanded = LoopValues.expansions(of: CommitMessages.strip(body))
        if !expanded.isEmpty {
            // 只有「外传」按代入后的重新认;别的类一条不少
            risks = expanded.reduce(risks.subtracting([.exfil])) { $0.union(classify($1)) }
        }
        // 引号里另跑的命令只认一次,不跟着每种代入重复
        risks.formUnion(embeddedRisks(body))
        // 收窄不许让删除变少:摘了正文的按原文再认一遍(代入只减「外传」,删除本来就在)
        if body != command, classify(command).union(embeddedRisks(command)).contains(.delete) { risks.insert(.delete) }
        // 密钥标记看原文:写在提交说明、文档正文里的也会换成真密钥
        if command.contains("⟦secret:") { risks.insert(.exfil) }
        if risks.contains(.opaque) { risks.remove(.run) } // 看不清的已经说了「运行代码」
        return risks
    }

    /// 切好的一条命令:归类要看的几种形态
    private struct Parsed {
        let loose: [CommandSegment]
        let quoted: [CommandSegment]
        let fed: Bool
        let reading: Bool
        let segments: [CommandSegment]

        init(_ stripped: String) {
            loose = CommandSegments.split(stripped)
            // 尊重引号的那一遍切不出来(引号没合上)就拿前一遍顶
            quoted = CommandSegments.quoted(stripped) ?? loose
            let plain = RiskyCommand.withoutDescriptorRedirects(stripped)
            let plainQuoted = CommandSegments.quoted(plain) ?? CommandSegments.split(plain)
            // 写出去或喂给别人、同一条里又有跑它的:只读程序的参数照认
            fed = RiskyCommand.feedsRunner(plain, plainQuoted)
            // 整条都是只读的(grep、echo…):引号里的字不再按分隔符切开认
            reading = !fed && RiskyCommand.isReadingOnly(plain, plainQuoted)
            segments = RiskyCommand.withFoundCommands(reading ? plainQuoted : loose + quoted)
        }
    }

    private static func embeddedRisks(_ command: String) -> Set<CommandRisk> {
        let stripped = CommitMessages.strip(command)
        return embeddedCommands(stripped, Parsed(stripped).quoted).reduce(into: []) { $0.formUnion(risks(in: $1)) }
    }

    private static func classify(_ command: String) -> Set<CommandRisk> {
        let stripped = CommitMessages.strip(command)
        let parsed = Parsed(stripped)
        let (quoted, segments) = (parsed.quoted, parsed.segments)
        var risks = segments.reduce(into: Set<CommandRisk>()) { $0.formUnion(Self.risks(of: $1, exempting: !parsed.fed)) }
        risks.formUnion(launchRisks(quoted))
        risks.formUnion(interfaceRisks(stripped, segments))
        if ScriptCommand.drivesUI(stripped) || drivesOtherApps(stripped, segments) { risks.insert(.ui) }
        if quoted.contains(where: isUnseenProgram) || runsDownload(parsed.loose) || borrowsLaunch(command)
            || hidesWhatRuns(stripped, segments) {
            risks.insert(.opaque)
        }
        risks.formUnion(actionRisks(command, quoted))
        if !parsed.reading, deletesInCode(stripped, segments) { risks.insert(.delete) }
        let judged = maskingSources(stripped)
        if editsOwnPrograms(judged, judged == stripped ? segments : Parsed(judged).segments) { risks.insert(.config) }
        return risks
    }

    /// `find -exec 命令 ;` 里的命令单独当一段
    static func withFoundCommands(_ segments: [CommandSegment]) -> [CommandSegment] {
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
        "dropdb": .delete,
    ]

    private static func strongRisk(of word: String) -> CommandRisk? {
        let name = CommandSegment.name(word)
        if name.hasPrefix("mkfs.") { return .system }
        if name.hasPrefix("newfs") { return .delete }
        return strongWords[name]
    }

    private static let systemPrograms: Set<String> = [
        "su", "diskutil", "shutdown", "reboot", "at", "csrutil", "spctl", "tccutil", "networksetup", "dscl",
    ]

    static func risks(of segment: CommandSegment, exempting: Bool = true) -> Set<CommandRisk> {
        // 只读程序的参数不认危险程序名;前面的包装(`sudo cat`)照认
        let named = exempting && onlyReads(segment) ? Array(segment.words.dropLast(segment.arguments.count)) : segment.words
        var risks = programRisks(of: segment, words: named)
        if segment.words.contains(where: namesCredentials) { risks.insert(.exfil) }
        return risks
    }

    /// 由程序名与它的子命令认出来的;`words` 是要拿去认危险程序名的那些
    static func programRisks(of segment: CommandSegment, words: [String]) -> Set<CommandRisk> {
        var risks = Set(words.compactMap(strongRisk))
        let program = segment.program
        let arguments = segment.arguments
        if systemPrograms.contains(program) || changesSystem(program, arguments) { risks.insert(.system) }
        if ["chmod", "chown"].contains(program),
           arguments.contains(where: { $0 == "--recursive" || CommandSegment.isShortFlag($0, containing: "R") }) {
            risks.insert(.system)
        }
        if ["truncate", "trash"].contains(program) || removesByVerb(program, arguments) { risks.insert(.delete) }
        if program == "find", arguments.contains("-delete") { risks.insert(.delete) }
        if program == "rsync", arguments.contains(where: isRsyncRemoval) { risks.insert(.delete) }
        if program == "git", let risk = gitRisk(arguments) { risks.insert(risk) }
        if program == "git-filter-repo" || changesRemote(program, arguments) || changesRemoteByVerb(program, arguments) {
            risks.insert(.remote)
        }
        if sendsOut(segment) { risks.insert(.exfil) }
        if fetches(segment) { risks.insert(.fetch) }
        if isOpaque(segment) { risks.insert(.opaque) }
        // `npx wrangler deploy`:包运行器里面那条再认一遍
        if let inner = runByPackageRunner(segment) { risks.formUnion(programRisks(of: inner, words: [])) }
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
        let sql = #"\b(drop\s+(table|database)|delete\s+from|truncate\s+table)\b"#
        if command.range(of: sql, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        // `TRUNCATE 表名` 只在数据库客户端里认:别处的 truncate 是一句话
        let clients: Set<String> = ["psql", "mysql", "mariadb", "sqlite3", "clickhouse"]
        if segments.contains(where: { clients.contains($0.program) }),
           command.range(of: #"\btruncate\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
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

    static func gitRisk(_ arguments: [String]) -> CommandRisk? {
        guard let call = gitCall(arguments), !gitHarmless.contains(call.verb) else { return nil }
        let subcommand = call.verb
        switch subcommand {
        case "send-email": return .send
        case "reflog" where ["expire", "delete"].contains(call.rest.first { !$0.hasPrefix("-") } ?? ""): return .delete
        case "filter-branch", "filter-repo": return .remote // 改写历史,接着就是强推
        default:
            guard CommandTables.discardsWork("git", subcommand, call.rest) else {
                return subcommand == "push" ? .push : nil
            }
            return subcommand == "push" ? .remote : .delete
        }
    }
}
