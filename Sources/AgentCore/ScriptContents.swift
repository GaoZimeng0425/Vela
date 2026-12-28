import Foundation

/// 脚本文件的内容按行归类(纯函数):只取高危,带行号。shell 一条逻辑行当一条命令,代码按语言认删除、起子进程、碰凭据
enum ScriptContents {
    enum Language { case shell, python, node, other }

    struct Finding: Equatable {
        let line: Int
        let risk: CommandRisk
        let text: String
    }

    /// 按谁来跑(`runner`,直接跑的是空串)、`#!`、扩展名认语言
    static func language(runner: String, path: String, text: String) -> Language {
        func named(_ program: String) -> Language? {
            if CommandSegment.shells.contains(program) { return .shell }
            if program.hasPrefix("python") { return .python }
            if ["node", "bun", "deno", "tsx", "ts-node", "swift", "php"].contains(program) { return .node }
            return program.isEmpty ? nil : .other
        }
        if let known = named(runner) { return known }
        if text.hasPrefix("#!") {
            let words = text.prefix { $0 != "\n" }.dropFirst(2).split(separator: " ").map { CommandSegment.name(String($0)) }
            if let known = named(words.first { $0 != "env" && !$0.hasPrefix("-") } ?? "") { return known }
        }
        switch (path as NSString).pathExtension.lowercased() {
        case "py": return .python
        case "js", "mjs", "cjs", "ts", "swift", "php": return .node
        case "rb", "pl", "lua": return .other
        default: return .shell // 没写 #! 的由 shell 跑
        }
    }

    static func findings(in text: String, _ language: Language) -> [Finding] {
        let lines = text.components(separatedBy: "\n")
        guard language == .shell else { return code(lines, from: 1, language) }
        let found = shell(lines, from: 1)
        // 先下载、隔几行再跑:一行一行看不出来
        let plain = lines.filter { !isComment($0, "#") }.joined(separator: "\n")
        guard !found.contains(where: { $0.risk == .opaque }), RiskyCommand.runsDownload(CommandSegments.split(plain)),
              let at = lines.firstIndex(where: { !isComment($0, "#") && matches($0, #"\b(curl|wget)\b"#) }) else { return found }
        return found + [Finding(line: at + 1, risk: .opaque, text: lines[at])]
    }

    // MARK: shell

    /// 逻辑行最多接几行(续行、没合上的引号):一个写错的引号不许把后面全吞掉
    private static let joinLimit = 60
    /// 一条逻辑行最多看这么多字:超长的单行(内嵌的 base64)归类要好几秒
    private static let unitLimit = 8192

    private static func shell(_ lines: [String], from first: Int) -> [Finding] {
        var found: [Finding] = []
        // 同样的行只归类一次
        var known: [String: Set<CommandRisk>] = [:]
        func highRisks(_ line: String) -> Set<CommandRisk> {
            if let risks = known[line] { return risks }
            let risks = Self.highRisks(String(line.prefix(unitLimit)))
            known[line] = risks
            return risks
        }
        var index = 0
        while index < lines.count {
            let start = index
            if isComment(lines[index], "#") { index += 1; continue }
            var unit = lines[index]
            index += 1
            var joined = unit
            var next = index
            while next < lines.count, next - start < joinLimit, joined.hasSuffix("\\") || !ShellWords.commands(in: joined).closed {
                joined += "\n" + lines[next]
                next += 1
            }
            if ShellWords.commands(in: joined).closed { (unit, index) = (joined, next) }
            // heredoc 的正文:喂给解释器的按代码认,只是打印出来的不认,其余当命令认
            var bodies: [(lines: ArraySlice<String>, from: Int)] = []
            for mark in heredocs(unit) {
                guard let end = lines[index...].firstIndex(where: { $0.drop { $0 == "\t" } == mark }) else { break }
                bodies.append((lines[index..<end], index))
                index = end + 1
            }
            let risks = highRisks(unit)
            found += risks.map { risk in
                let at = (start..<min(index, start + unit.components(separatedBy: "\n").count))
                    .first { start + 1 < index && highRisks(lines[$0]).contains(risk) } ?? start
                // 单看哪一行都认不出(续行拼起来才是)的,写整条
                let alone = highRisks(lines[at]).contains(risk)
                return Finding(line: first + at, risk: risk, text: alone ? lines[at] : unit)
            }
            for body in bodies {
                switch feeds(unit) {
                case .printed: break
                case .code(let language): found += code(Array(body.lines), from: first + body.from, language)
                case .commands: found += shell(Array(body.lines), from: first + body.from)
                }
            }
        }
        return found
    }

    /// 一条逻辑行踩中的高危。程序名是变量、命令替换在脚本里太常见(变量就在同一个文件里赋的值),不算看不清;
    /// open 也不算:没写在命令里的 open 沙箱会拦
    static func highRisks(_ line: String) -> Set<CommandRisk> {
        guard !line.isEmpty else { return [] }
        var risks = RiskyCommand.risks(in: line).filter { $0.isHighRisk && $0 != .opaque }
        if hides(line) { risks.insert(.opaque) }
        return risks
    }

    private static func hides(_ line: String) -> Bool {
        let stripped = CommitMessages.strip(line)
        let loose = CommandSegments.split(stripped)
        let quoted = CommandSegments.quoted(stripped) ?? loose
        let segments = RiskyCommand.withFoundCommands(loose + quoted)
        return segments.contains { segment in
            if !RiskyCommand.onlyReads(segment), segment.words.contains(where: { CommandSegment.name($0) == "eval" }) { return true }
            return !segment.substitutedProgram && RiskyCommand.isOpaque(segment)
        }
            || quoted.contains { $0.command.first?.contains { "$`".contains($0) } == false && RiskyCommand.isUnseenProgram($0) }
            || RiskyCommand.launchRisks(quoted.filter { $0.program != "open" }).contains(.opaque)
            || RiskyCommand.runsDownload(loose) || RiskyCommand.hidesWhatRuns(stripped, segments)
    }

    private enum Feed { case printed, commands, code(Language) }

    private static func feeds(_ head: String) -> Feed {
        let segments = CommandSegments.quoted(head) ?? CommandSegments.split(head)
        if let runner = segments.first(where: { CommandSegment.isInterpreter($0.program) }) {
            return .code(runner.program.hasPrefix("python") ? .python : ["node", "bun", "deno"].contains(runner.program) ? .node : .other)
        }
        let prints = segments.contains { $0.program == "cat" } && !RiskyCommand.withoutDescriptorRedirects(head).contains(">")
            && !segments.contains { $0.piped }
        return prints ? .printed : .commands
    }

    private static func heredocs(_ line: String) -> [String] {
        guard line.contains("<<") else { return [] }
        return line.matches(of: #/(?:^|[^<])<<-?[ \t]*(?:'([^']+)'|"([^"]+)"|\\?([A-Za-z_][A-Za-z0-9_]*))/#).map { match in
            String(match.output.1 ?? match.output.2 ?? match.output.3 ?? "")
        }
    }

    // MARK: 代码

    private static let sql = #"\b(drop\s+(table|database)|delete\s+from|truncate\s+table)\b"#
    private static let calls = #"os\.(remove|unlink|rmdir|removedirs)|shutil\.rmtree|\bfs(\.promises)?\.(rm|unlink)|\b(rm|unlink|rmdir)Sync"#
        + #"|\.unlink\(|File\.delete|FileUtils\.rm|\brimraf\b|\bsend2trash\b|\bremoveItem\(|(?<![.\w$]|def |function |func )(rm|unlink|rmdir)\s*\("#
    static let spawns = #"subprocess|os\.(system|popen|exec|spawn)|child_process|\b(system|spawn|spawnSync|execSync|execFile|execFileSync|Popen)\b"#
    private static let evals = #"(?<![.\w$])eval\s*\("#
    private static let positional = "CGEvent|pyautogui"

    private static func code(_ lines: [String], from first: Int, _ language: Language) -> [Finding] {
        let comment = language == .node ? "//" : "#"
        let all = lines.map { isComment($0, comment) ? "" : $0 }
        let starts = matches(all.joined(separator: "\n"), spawns)
        var found: [Finding] = []
        // 同样的字符串只归类一次:密集起子进程的长文件不然要好几秒
        var known: [String: Set<CommandRisk>] = [:]
        func spawnedOnce(_ command: String) -> Set<CommandRisk> {
            if let risks = known[command] { return risks }
            let risks = spawned(command)
            known[command] = risks
            return risks
        }
        for (offset, line) in all.enumerated() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            var risks: Set<CommandRisk> = []
            if matches(line, sql, .caseInsensitive) || matches(line, calls) { risks.insert(.delete) }
            if matches(line, evals) || matches(line, positional) { risks.insert(.opaque) }
            let strings = literals(line)
            if strings.contains(where: { $0.split(separator: " ").contains { RiskyCommand.namesCredentials(String($0)) } }) { risks.insert(.exfil) }
            if starts, !strings.isEmpty {
                // ["git", "push", "--force"] 连起来是一条命令;单个字符串自己可能就是一条
                for command in Set([strings.joined(separator: " ")] + strings) { risks.formUnion(spawnedOnce(command)) }
            }
            found += risks.map { Finding(line: first + offset, risk: $0, text: line) }
        }
        return found
    }

    /// 字符串里写着的命令:第一个词得是个认得的程序,不然只是一句话
    private static func spawned(_ command: String) -> Set<CommandRisk> {
        let program = CommandSegment.words(of: command).first.map(CommandSegment.name) ?? ""
        guard programs.contains(program) else { return [] }
        return highRisks(command)
    }

    private static let programs: Set<String> = [
        "rm", "rmdir", "unlink", "shred", "dd", "sudo", "doas", "su", "diskutil", "shutdown", "reboot", "launchctl", "defaults", "crontab",
        "git", "gh", "curl", "wget", "scp", "sftp", "rsync", "ssh", "nc", "security", "npm", "pnpm", "yarn", "docker", "kubectl", "aws",
        "gsutil", "rclone", "terraform", "vercel", "wrangler", "osascript", "tmux", "find", "trash", "sh", "bash", "zsh", "/bin/sh", "env", "xattr", "chmod",
    ]

    private static func literals(_ line: String) -> [String] {
        line.matches(of: #/"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|`([^`]*)`/#).map { String($0.output.1 ?? $0.output.2 ?? $0.output.3 ?? "") }
    }

    private static func isComment(_ line: String, _ mark: String) -> Bool {
        line.drop { $0 == " " || $0 == "\t" }.hasPrefix(mark)
    }

    private static func matches(_ text: String, _ pattern: String, _ options: String.CompareOptions = []) -> Bool {
        text.range(of: pattern, options: options.union(.regularExpression)) != nil
    }
}
