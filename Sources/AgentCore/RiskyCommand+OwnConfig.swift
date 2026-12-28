import Foundation

/// 改 Vela 自己的配置里写着「要跑哪个程序」的那几样:mcp.json、hooks.json、plugins。
/// 那些程序由 Vela 拉起、不在脚本沙箱里,所以写之前问一次(2026-12-26 起沙箱不再封 ~/.vela)
extension RiskyCommand {
    /// 只读的不算;认不出是读还是写的当写
    static func editsOwnPrograms(_ command: String, _ segments: [CommandSegment]) -> Bool {
        if segments.contains(where: fillsConfigFolder) { return true }
        guard matches(#"(^|[\s/~"'=(])\.vela(?![\w.-])"#, command), matches(programFiles, command) else { return false }
        if matches(#">[|!]?\s*[^\s;|&]*("# + programFiles + ")", command) { return true }
        // `cd ~/.vela/plugins && ls`:别的段都只读、也没有往文件里写,挪进去才不算写
        let writesOut = matches(#">(?!\s*/dev/null)"#, withoutDescriptorRedirects(command))
        let onlyLooks = !writesOut && segments.allSatisfy { $0.program == "cd" || onlyReadsConfig($0) }
        return segments.contains { segment in
            segment.words.contains { matches(programFiles, $0) } && !onlyReadsConfig(segment)
                && !(segment.program == "cd" && onlyLooks)
        }
    }

    // MARK: 复制来源

    /// 把只被读的来源路径遮掉再认:从别处的 plugins 复制进 skills 不是改 Vela 的配置。
    /// 只在命令里每一处 `.vela` 都是 `.vela/skills`、又没有 `..` 时遮;复制还要目的地那个词自己
    /// 指着 skills 且看得清(见 `staysInSkills`)。软链接、变量里藏的 `..` 认不出
    static func maskingSources(_ command: String) -> String {
        let bare = command.filter { !"\"'\\".contains($0) }
        guard [command, bare].allSatisfy({ !matches(#"\.vela(?!/skills(?![^/\s;&|()<>"']))"#, $0) }), !command.contains("..") else {
            return command
        }
        let parsed = ShellWords.commands(in: command)
        let climbs = parsed.list.flatMap(\.words).contains { range in
            let word = CommandSegment.unquoted(command[range])
            return matches(#"\.vela"#, word) && word.contains("..")
        }
        guard parsed.closed, !climbs else { return command }
        var result = command
        for range in parsed.list.flatMap({ sourceWords($0.words, in: command) }).reversed() {
            result.replaceSubrange(range, with: maskingPaths(String(command[range])))
        }
        return result
    }

    /// 一条命令里只被读的那些参数
    private static func sourceWords(_ words: [Range<String.Index>], in command: String) -> [Range<String.Index>] {
        let plain = words.map { CommandSegment.unquoted(command[$0]) }
        let segment = CommandSegment(words: plain, piped: false, hereString: false, processInput: false,
                                     substitution: false, substitutedProgram: false)
        guard !segment.command.isEmpty, !plain.contains(where: CommandSegment.isXargs) else { return [] } // xargs 往后接的才是目的地
        let arguments = withoutRedirects(words.suffix(segment.arguments.count), in: command)
        let positional = arguments.filter { !command[$0].hasPrefix("-") }
        switch segment.program {
        case "cp", "rsync", "ditto": // `mv` 会把来源挪走,照旧问
            guard let target = positional.last, staysInSkills(String(command[target])) else { return [] }
            return Array(positional.dropLast())
        case "sed": return onlyReadsConfig(segment) ? positional : []
        default: return readers.contains(segment.program) ? arguments : []
        }
    }

    /// 目的地写明在 `.vela/skills` 底下:没有能爬出去或展开成别处的 `..`、花括号、命令替换、通配
    private static func staysInSkills(_ word: String) -> Bool {
        let target = CommandSegment.unquoted(Substring(word))
        return matches(#"\.vela/skills(/|$)"#, target) && !target.contains("..")
            && !["{", "$(", "`", "*", "?", "["].contains { target.contains($0) }
    }

    /// 重定向目标是往里写的,不能当来源
    private static func withoutRedirects(
        _ words: ArraySlice<Range<String.Index>>, in command: String
    ) -> [Range<String.Index>] {
        var kept: [Range<String.Index>] = []
        var isTarget = false
        for range in words {
            let word = String(command[range])
            let unquoted = word.replacingOccurrences(
                of: #"'[^']*'|"(\\.|[^"\\])*"|\\."#, with: "", options: .regularExpression
            )
            if isTarget {
                isTarget = false
            } else if word.range(of: #"^[0-9]*(>>?|<)\z"#, options: .regularExpression) != nil {
                isTarget = true
            } else if !unquoted.contains(where: { "<>".contains($0) }) {
                kept.append(range)
            }
        }
        return kept
    }

    /// 词里以 `/`、`~/`、`$HOME/` 起头、指着别处 mcp.json / hooks.json / plugins 的路径
    private static func maskingPaths(_ word: String) -> String {
        let path = #"(?:(?<![^|:=,\s])|(?<=^["']))(?:~|\$HOME|\$\{HOME\})?/[^\s"'|;,:\\<>]*"#
        var result = word
        var from = word.startIndex
        var found: [Range<String.Index>] = []
        while let range = word.range(of: path, options: .regularExpression, range: from..<word.endIndex) {
            if namesOtherPrograms(String(word[range])) { found.append(range) }
            from = range.upperBound
        }
        for range in found.reversed() {
            result.replaceSubrange(range, with: "SOURCE")
        }
        return result
    }

    private static func namesOtherPrograms(_ path: String) -> Bool {
        guard !matches(#"\.vela"#, path),
              let target = path.range(of: programFiles, options: [.regularExpression, .caseInsensitive]) else { return false }
        // 到文件名为止要看得清:变量、通配、花括号能指到别处
        let head = String(path[..<target.upperBound])
            .replacingOccurrences(of: #"^\$(HOME|\{HOME\})"#, with: "", options: .regularExpression)
        return !head.contains { "$*?[]{}`".contains($0) }
    }

    private static let programFiles = #"\b(mcp|hooks)\.json|(?<![\w.-])plugins(?![\w.-])"#

    private static let readers: Set<String> = [
        "cat", "ls", "head", "tail", "less", "grep", "egrep", "fgrep", "rg", "jq", "wc", "stat", "diff", "cmp", "file", "du",
        "shasum", "md5", "test", "[", "echo", "printf", "chmod", "open",
    ]

    private static func onlyReadsConfig(_ segment: CommandSegment) -> Bool {
        let arguments = segment.arguments
        if segment.program == "sed" {
            return !arguments.contains { CommandSegment.isShortFlag($0, containing: "i") || $0.hasPrefix("--in-place") }
        }
        if segment.program == "find" { return !arguments.contains { $0.hasPrefix("-exec") || $0.hasPrefix("-ok") } }
        // `python3 -m json.tool 文件`:只给一个文件是打印,给两个是写进第二个
        if CommandSegment.isInterpreter(segment.program), arguments.prefix(2) == ["-m", "json.tool"] {
            return arguments.dropFirst(2).filter { !$0.hasPrefix("-") }.count == 1
        }
        return readers.contains(segment.program)
    }

    /// 整个倒进 ~/.vela:命令里没有文件名,看不出盖了哪几个
    private static func fillsConfigFolder(_ segment: CommandSegment) -> Bool {
        let arguments = segment.arguments
        let after = { (option: String) in arguments.firstIndex(of: option).flatMap { arguments.dropFirst($0 + 1).first } }
        let targets: [String] = switch segment.program {
        // 第一个是来源(`cp -R ~/.vela 备份` 是读);不只看最后一个:后面可能跟着重定向
        case "cp", "mv", "rsync", "ditto": Array(arguments.filter { !$0.hasPrefix("-") }.dropFirst())
        case "unzip": [after("-d")].compactMap(\.self)
        case "tar": [after("-C")].compactMap(\.self)
        default: []
        }
        return targets.contains { matches(#"(^|/)\.vela/?$"#, $0) }
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
