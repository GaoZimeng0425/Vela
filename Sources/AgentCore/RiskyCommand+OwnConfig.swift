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
