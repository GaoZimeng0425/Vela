import Foundation

/// 给自己放行的写法:直接拒(ADR-0025 第 9 节第 8 条)
extension RiskyCommand {
    /// nil = 不拒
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

    // MARK: - 直接拒

    private static let ownDomain = "com.gaozimeng.vela"

    /// `defaults` 的动词与域(跳过 `-currentHost`、`-host 名`)
    static func defaultsCall(_ arguments: [String]) -> (verb: String, domain: String?) {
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
