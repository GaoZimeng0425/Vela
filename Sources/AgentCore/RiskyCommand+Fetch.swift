import Foundation

/// 装软件包、跑下载来的代码(能「始终允许」,但不跟着普通命令一起放),以及普通推送
extension RiskyCommand {
    /// 一段是不是装包、下载下来就跑、进容器执行、改配置
    static func fetches(_ segment: CommandSegment) -> Bool {
        let program = segment.program
        let arguments = segment.arguments
        if ["npx", "uvx", "bunx"].contains(program) || borrowsPackages(segment) { return true }
        if program == "pipx" { return ["run", "install", "upgrade", "upgrade-all", "inject", "reinstall"].contains(arguments.first) }
        if program.hasPrefix("python"), Array(arguments.prefix(2)) == ["-m", "pip"] {
            return runsOtherCode("pip", Array(arguments.dropFirst(2)))
        }
        if program == "uv" { return uvFetches(arguments) }
        if program == "helm" || program == "kubectl" || CommandTables.families.contains(program) || program == "bun" {
            return runsOtherCode(program, arguments)
        }
        return false
    }

    /// `uv run --with 包`:拆包装后只剩被跑的那条,要看原来的词
    private static func borrowsPackages(_ segment: CommandSegment) -> Bool {
        let words = segment.words.drop(while: CommandSegment.isAssignment)
        guard words.first.map(CommandSegment.name) == "uv" else { return false }
        return words.contains { $0 == "--with" || $0.hasPrefix("--with=") || $0.hasPrefix("--with-") }
    }

    private static func uvFetches(_ arguments: [String]) -> Bool {
        let named = arguments.filter { !$0.hasPrefix("-") }
        switch named.first {
        case "add", "sync": return true
        case "pip": return ["install", "sync"].contains(named.dropFirst().first)
        case "tool": return ["run", "install", "upgrade"].contains(named.dropFirst().first)
        case "python": return named.dropFirst().first == "install"
        default: return false
        }
    }

    private static func runsOtherCode(_ program: String, _ arguments: [String]) -> Bool {
        // 不带子命令的 `yarn` 就是安装
        if program == "yarn", arguments.allSatisfy({ $0.hasPrefix("-") }) {
            return !arguments.contains { ["-v", "--version", "-h", "--help"].contains($0) }
        }
        // 能让只读子命令去执行命令、写文件的选项
        if arguments.contains(where: CommandTables.isDangerousOption) { return true }
        if ["docker", "podman", "kubectl"].contains(program), subcommands(arguments).contains(where: { $0.word == "run" }) {
            return true
        }
        return subcommands(arguments).contains { found in
            if CommandTables.runsOtherCode(program, found.word, inGroup: false) { return true }
            // `go run 模块@版本`:从网上下载并运行
            if program == "go", found.word == "run", found.rest.first(where: { !$0.hasPrefix("-") })?.contains("@") == true {
                return true
            }
            guard CommandTables.groups[program] == found.word.lowercased(),
                  let third = found.rest.first(where: { !$0.hasPrefix("-") }) else { return false }
            // `swift package <地址>` 会去装插件
            return third.contains("/") || CommandTables.runsOtherCode(program, third, inGroup: true)
        }
    }

    /// 可能是子命令的词与它后面的。选项排在前面时分不清下一个词是不是它的值(`npm --prefix x install`):两个都看
    private static func subcommands(_ arguments: [String]) -> [(word: String, rest: [String])] {
        var found: [(word: String, rest: [String])] = []
        var afterOption = false
        for (index, word) in arguments.enumerated() {
            if word.hasPrefix("-") {
                afterOption = !word.contains("=")
                continue
            }
            found.append((word, Array(arguments.dropFirst(index + 1))))
            if !afterOption { break }
            afterOption = false
        }
        return found
    }

    /// 装包、推送之外还跑了别的:那些照「普通命令」一起问,免得「始终允许 git push」连前面的脚本也放了
    static func hasOtherCommands(_ command: String) -> Bool {
        // `2>&1` 会被按 `&` 切出一段「1」,先拿掉描述符之间的重定向
        let stripped = CommitMessages.strip(command)
            .replacingOccurrences(of: #"[0-9]*>&[0-9-]+"#, with: "", options: .regularExpression)
        let segments = CommandSegments.quoted(stripped) ?? CommandSegments.split(stripped)
        return segments.contains { segment in
            segment.program != "cd" && !fetches(segment) && !pushes(segment)
        }
    }

    static func pushes(_ segment: CommandSegment) -> Bool {
        segment.program == "git" && gitRisk(segment.arguments) == .push
    }
}
