import Foundation

/// 代码文件(python、node 等)的归类:不走 shell 切词,只认删除、起子进程写着的命令、凭据、eval 与按坐标点击
extension ScriptContents {
    private static let sql = #"\b(drop\s+(table|database)|delete\s+from|truncate\s+table)\b"#
    private static let calls = #"os\.(remove|unlink|rmdir|removedirs)|shutil\.rmtree|\bfs(\.promises)?\.(rm|unlink)|\b(rm|unlink|rmdir)Sync"#
        + #"|\.unlink\(|File\.delete|(?<!def |function |func )\brmtree\s*\(|\bfsp\.(rm|unlink|rmdir)\s*\(|\bfrom\s+os\s+import\b.*\b(remove|unlink|rmdir)\b|FileUtils\.rm|\brimraf\b|\bsend2trash\b|\bremoveItem\(|(?<![.\w$]|def |function |func )(rm|unlink|rmdir)\s*\("#
    private static let spawns = #"subprocess|os\.(system|popen|exec|spawn)|child_process|\b(system|spawn|spawnSync|execSync|execFile|execFileSync|Popen)\b"#
    private static let evals = #"(?<![.\w$])eval\s*\("#
    private static let positional = "CGEvent|pyautogui"
    /// 凭据路径里一定带着的几段(\`RiskyCommand.namesCredentials\` 认的是它们的子集)
    private static let credentials = #"\.ssh|\.aws|\.gnupg|\.netrc|keychains|\.env|\.kube|\.config/gh|\.npmrc|\.docker"#

    /// 起进程的调用、没合上的列表最多往下接几行
    private static let regionLimit = 30

    static func code(_ lines: [String], from first: Int, _ language: Language, _ progress: Progress) -> [Finding] {
        let comment = language == .node ? "//" : "#"
        let all = lines.map { isComment($0, comment) ? "" : $0 }
        let whole = all.joined(separator: "\n")
        let starts = matches(whole, spawns)
        // 整篇一样都没提到的不用逐行看
        guard starts || matches(whole, sql, .caseInsensitive) || matches(whole, [calls, evals, positional].joined(separator: "|"))
            || matches(whole, credentials, .caseInsensitive) else { return [] }
        // 同样的字符串只归类一次:密集起子进程的长文件不然要好几秒
        var known: [String: Set<CommandRisk>] = [:]
        func spawnedOnce(_ command: String) -> Set<CommandRisk> {
            if let risks = known[command] { return risks }
            if command.count > unitLimit { progress.clipped = true }
            let risks = spawned(String(command.prefix(unitLimit)))
            known[command] = risks
            return risks
        }
        var found: [Finding] = []
        for (offset, line) in all.enumerated() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            if progress.isOver() { return [] }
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
        if starts { found += regions(all, from: first, language, progress, spawnedOnce) }
        var seen: Set<String> = []
        return found.filter { seen.insert("\($0.line) \($0.risk)").inserted }
    }

    /// 跨行的写法:参数一行一个的列表、三引号与反引号里的整段脚本(先存进变量、别处再跑的也算)
    private static func regions(_ lines: [String], from first: Int, _ language: Language, _ progress: Progress,
                                _ risks: (String) -> Set<CommandRisk>) -> [Finding] {
        let source = SourceScan(lines, comment: language == .node ? "//" : "#")
        var found: [Finding] = []
        var covered = -1
        // 要按 shell 归类的多行字符串;行首就是三引号的是说明文字,写在起进程调用里的除外
        var scripts = Set(source.literals.indices.filter { index in
            let literal = source.literals[index]
            return literal.value.contains("\n") && !matches(lines[literal.line], #"^\s*[rRuUbBfF]{0,2}("""|''')"#)
        })
        for index in lines.indices {
            if progress.isOver() { return [] }
            let spawning = matches(lines[index], spawns)
            guard spawning || (index > covered && source.opens[index] > 0) else { continue }
            var depth = 0
            var end = index
            while end < lines.count, end - index < regionLimit {
                depth += source.depth[end]
                if depth <= 0, end >= index { break }
                end += 1
            }
            end = min(end, lines.count - 1)
            covered = max(covered, end)
            let inside = source.literals.filter { $0.line >= index && $0.line <= end }
            found += joined(inside.filter { !$0.value.contains("\n") }, lines, from: first, progress, risks)
            guard spawning else { continue }
            scripts.formUnion(source.literals.indices.filter { at in
                let literal = source.literals[at]
                return literal.line >= index && literal.line <= end && literal.value.contains("\n")
            })
        }
        for literal in scripts.sorted().map({ source.literals[$0] }) {
            found += shell(literal.value.components(separatedBy: "\n"), from: first + literal.line, progress)
        }
        return found
    }

    /// 几行里的字符串连起来当一条命令;行号取接到哪一个时认出来的
    private static func joined(_ literals: [SourceScan.Literal], _ lines: [String], from first: Int, _ progress: Progress,
                               _ risks: (String) -> Set<CommandRisk>) -> [Finding] {
        guard Set(literals.map(\.line)).count > 1 else { return [] }
        let all = risks(literals.map(\.value).joined(separator: " "))
        return all.map { risk in
            let count = (1...literals.count).first {
                !progress.isOver() && risks(literals.prefix($0).map(\.value).joined(separator: " ")).contains(risk)
            }
            let line = literals[(count ?? literals.count) - 1].line
            return Finding(line: first + line, risk: risk, text: lines[line])
        }
    }

    /// 字符串里写着的命令:按 \`;\` \`&\` \`|\`、换行切开,有一段以认得的程序开头就归类整条,不然只是一句话
    private static func spawned(_ command: String) -> Set<CommandRisk> {
        let text = command.replacingOccurrences(of: "\\n", with: "\n")
        let runs = text.split { ";&|\n".contains($0) }.contains { part in
            programs.contains(CommandSegment.words(of: String(part)).first.map(CommandSegment.name) ?? "")
        }
        return runs ? highRisks(text) : []
    }

    private static let programs: Set<String> = [
        "rm", "rmdir", "unlink", "shred", "dd", "sudo", "doas", "su", "diskutil", "shutdown", "reboot", "launchctl", "defaults", "crontab",
        "git", "gh", "curl", "wget", "scp", "sftp", "rsync", "ssh", "nc", "security", "npm", "pnpm", "yarn", "docker", "kubectl", "aws",
        "gsutil", "rclone", "terraform", "vercel", "wrangler", "osascript", "tmux", "find", "trash", "sh", "bash", "zsh", "/bin/sh", "env", "xattr", "chmod",
    ]

    private static func literals(_ line: String) -> [String] {
        line.matches(of: #/"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|`([^`]*)`/#).map { String($0.output.1 ?? $0.output.2 ?? $0.output.3 ?? "") }
    }
}
