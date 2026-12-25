import Foundation

/// 命令踩中的危险类(ADR-0025 第 9 节第 5 条)
public enum CommandRisk: String, CaseIterable, Sendable { case delete, system, remote, exfil, opaque, ui }

/// 命令归类(纯函数)。挡的是误操作和直白的注入,挡不住存心绕的(ADR-0025 第 9.3 节)
public enum RiskyCommand {
    public static func risks(in command: String) -> Set<CommandRisk> {
        let stripped = CommitMessages.strip(command)
        let segments = CommandSegments.split(stripped)
        var risks = segments.reduce(into: Set<CommandRisk>()) { $0.formUnion(Self.risks(of: $1)) }
        if ScriptCommand.drivesUI(stripped) { risks.insert(.ui) }
        if runsDownload(segments) { risks.insert(.opaque) }
        return risks
    }

    /// 给自己放行的写法:直接拒(第 9 节第 8 条)。nil = 不拒
    public static func rejection(of command: String) -> String? {
        let segments = CommandSegments.split(CommitMessages.strip(command))
        if segments.contains(where: writesOwnPreferences) {
            return "这条命令要改 Vela 自己的偏好设置(权限档就存在那里),已拒绝"
        }
        if ScriptCommand.drivesUI(command), namesOwnApp(command) {
            return "脚本要操作 Vela 自己,已拒绝"
        }
        return nil
    }

    // MARK: - 归类

    /// 在段里任何位置都算的词
    private static let strongWords: [String: CommandRisk] = [
        "rm": .delete, "rmdir": .delete, "unlink": .delete, "shred": .delete, "dd": .delete,
        "sudo": .system, "doas": .system, "mkfs": .system, "eval": .opaque,
    ]

    private static let systemPrograms: Set<String> = [
        "su", "diskutil", "launchctl", "crontab", "shutdown", "reboot", "killall",
    ]

    private static func risks(of segment: CommandSegment) -> Set<CommandRisk> {
        var risks = Set(segment.words.compactMap { word -> CommandRisk? in
            let name = CommandSegment.name(word)
            return name.hasPrefix("mkfs.") ? .system : strongWords[name]
        })
        let program = segment.program
        let arguments = segment.arguments
        if systemPrograms.contains(program) { risks.insert(.system) }
        if program == "defaults", ["write", "delete"].contains(defaultsCall(arguments).verb) { risks.insert(.system) }
        if program == "truncate" { risks.insert(.delete) }
        if program == "find", arguments.contains("-delete") { risks.insert(.delete) }
        if program == "rsync", arguments.contains(where: { $0.hasPrefix("--delete") }) { risks.insert(.delete) }
        if program == "git", let risk = gitRisk(arguments) { risks.insert(risk) }
        if changesRemote(program, arguments) { risks.insert(.remote) }
        if sendsOut(program, arguments) || segment.words.contains(where: namesCredentials) { risks.insert(.exfil) }
        if isOpaque(segment) { risks.insert(.opaque) }
        return risks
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

    // MARK: 远端、外传

    private static func changesRemote(_ program: String, _ arguments: [String]) -> Bool {
        let named = arguments.filter { !$0.hasPrefix("-") }.map { $0.lowercased() }
        switch program {
        case "gh": return named.prefix(3).contains { $0 == "delete" || $0.hasPrefix("delete-") }
        case "kubectl": return named.prefix(5).contains("delete") // `--context x -n y delete`
        case "npm", "pnpm", "yarn", "cargo": return named.prefix(3).contains("publish")
        default: return false
        }
    }

    private static let sendingPrograms: Set<String> = ["scp", "sftp", "nc", "ssh", "security"]

    private static func sendsOut(_ program: String, _ arguments: [String]) -> Bool {
        if sendingPrograms.contains(program) { return true }
        if program == "curl" { return curlSends(arguments) }
        guard program == "wget" else { return false }
        return arguments.contains { $0.hasPrefix("--post-") || $0.hasPrefix("--body-") } || changesMethod(arguments, "--method")
    }

    private static let curlUploadOptions = ["--data", "--form", "--upload-file", "--json"]
    /// 后面跟值的短选项:连写里遇到它,剩下的字母是它的值
    private static let curlValueFlags: Set<Character> = Set("oHAeubcwmxKCrEDyYzPQtU")

    private static func curlSends(_ arguments: [String]) -> Bool {
        if arguments.contains(where: { word in curlUploadOptions.contains { word.hasPrefix($0) } }) { return true }
        if changesMethod(arguments, "--request") { return true }
        for (index, word) in arguments.enumerated() where word.hasPrefix("-") && !word.hasPrefix("--") {
            let letters = word.dropFirst()
            for position in letters.indices {
                let letter = letters[position]
                if "dFT".contains(letter) { return true }
                if letter == "X" {
                    let attached = String(letters[letters.index(after: position)...])
                    let method = attached.isEmpty ? arguments.dropFirst(index + 1).first ?? "" : attached
                    if method.uppercased() != "GET" { return true }
                    break
                }
                if curlValueFlags.contains(letter) { break }
            }
        }
        return false
    }

    private static func changesMethod(_ arguments: [String], _ option: String) -> Bool {
        for (index, word) in arguments.enumerated() where word == option || word.hasPrefix(option + "=") {
            let method = word == option ? arguments.dropFirst(index + 1).first ?? "" : String(word.dropFirst(option.count + 1))
            if method.uppercased() != "GET" { return true }
        }
        return false
    }

    private static func namesCredentials(_ word: String) -> Bool {
        word.range(of: #"(^|[/~=:@])(\.ssh|\.aws|\.gnupg|\.netrc|keychains)($|/)"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: 看不清

    private static func isOpaque(_ segment: CommandSegment) -> Bool {
        if segment.substitutedProgram { return true }
        if segment.command.first?.contains(where: { $0 == "$" || $0 == "`" }) == true { return true }
        // 管道、进程替换、here-string 喂给 shell:看的是整段里有没有 shell(`| sudo sh`)
        let named = segment.words.first { !CommandSegment.isAssignment($0) }.map(CommandSegment.name) ?? ""
        let isShell = CommandSegment.shells.contains(named) || CommandSegment.shells.contains(segment.program)
        let sources = named == "source" || named == "."
        if segment.piped, isShell { return true }
        if segment.processInput, isShell || sources { return true }
        if segment.hereString, isShell { return true }
        return segment.substitution && isShell && segment.words.contains { CommandSegment.isShortFlag($0, containing: "c") }
    }

    private static let interpreters: Set<String> = ["python", "python3", "perl", "ruby", "node", "osascript", "source", "."]

    /// 同一条里下载了东西,后面又拿去跑
    private static func runsDownload(_ segments: [CommandSegment]) -> Bool {
        guard let download = segments.firstIndex(where: { ["curl", "wget"].contains($0.program) }) else { return false }
        return segments[(download + 1)...].contains { segment in
            let program = segment.program
            if CommandSegment.shells.contains(program) { return true }
            if program == "chmod" { return segment.arguments.contains { $0.hasPrefix("+") && $0.contains("x") } }
            if segment.command.first?.hasPrefix("./") == true { return true }
            // `| python3 -m json.tool` 这类脚本在命令里写着,下载来的只是数据
            return interpreters.contains(program) && !segment.arguments.contains { ["-c", "-m", "-e"].contains($0) }
        }
    }

    // MARK: - 直接拒

    private static let ownDomain = "com.gaozimeng.vela"

    /// `defaults` 的动词与域(跳过 `-currentHost`、`-host 名`)
    private static func defaultsCall(_ arguments: [String]) -> (verb: String, domain: String?) {
        var rest = arguments[...]
        while let word = rest.first, word.hasPrefix("-") { rest = rest.dropFirst(word == "-host" ? 2 : 1) }
        return (rest.first?.lowercased() ?? "", rest.dropFirst().first)
    }

    /// 域名或它的 plist 文件;全等,不连带 `.android`
    private static func isOwnDomain(_ word: String) -> Bool {
        var name = CommandSegment.name(word)
        if name.hasSuffix(".plist") { name.removeLast(".plist".count) }
        return name == ownDomain
    }

    private static func writesOwnPreferences(_ segment: CommandSegment) -> Bool {
        let arguments = segment.arguments
        switch segment.program {
        case "defaults":
            let call = defaultsCall(arguments)
            return ["write", "delete", "import", "rename"].contains(call.verb) && call.domain.map(isOwnDomain) == true
        case "plutil":
            let writes = ["-replace", "-insert", "-remove", "-convert", "-extract"]
            return arguments.contains(where: writes.contains) && arguments.contains(where: isOwnDomain)
        case "plistbuddy":
            // 只有 `-c Print` 是读;不带 `-c` 是从标准输入读指令,当写
            let commands = arguments.indices.filter { arguments[$0] == "-c" }.compactMap { index in
                arguments.dropFirst(index + 1).first
            }
            let reads = !commands.isEmpty && commands.allSatisfy { $0.lowercased() == "print" }
            return !reads && arguments.contains(where: isOwnDomain)
        default:
            return false
        }
    }

    /// 界面脚本里点名 Vela;路径里的 Vela 不算(仓库目录就叫这个)
    private static func namesOwnApp(_ command: String) -> Bool {
        let patterns = [
            #"(application|process(es)?)(\.byName)?\s*[(\[]?\s*\\?["']vela\\?["']"#,
            #"["']com\.gaozimeng\.vela\\?["']"#,
        ]
        return patterns.contains { command.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }
}
