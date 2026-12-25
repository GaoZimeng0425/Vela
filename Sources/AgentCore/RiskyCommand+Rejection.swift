import Foundation

/// 给自己放行的写法:直接拒(ADR-0025 第 9 节第 8 条)
extension RiskyCommand {
    /// nil = 不拒。往终端打字没有沙箱兜着,令牌那条只看文件名
    public static func rejection(of command: String, typedIntoTerminal: Bool = false) -> String? {
        if namesToken(command, typedIntoTerminal) {
            return "这条命令要碰 Vela 的远程连接令牌,已拒绝"
        }
        let stripped = CommitMessages.strip(command)
        let quoted = CommandSegments.quoted(stripped) ?? []
        if (CommandSegments.split(stripped) + quoted).contains(where: writesOwnPreferences) {
            return "这条命令要改 Vela 自己的偏好设置(权限档就存在那里),已拒绝"
        }
        if ScriptCommand.drivesUI(command), namesOwnApp(command), !onlyShowsNotices(command) {
            return "脚本要操作 Vela 自己,已拒绝"
        }
        return embeddedCommands(stripped, quoted).lazy.compactMap { inner in
            rejection(of: inner, typedIntoTerminal: typedIntoTerminal)
        }.first
    }

    /// run_script 读令牌另有沙箱封着,这里只拒写明了位置的;搜源码、提交说明里提到不算
    private static func namesToken(_ command: String, _ typed: Bool) -> Bool {
        if typed { return command.contains("remote-token") }
        let stripped = CommitMessages.strip(command)
        return stripped.contains("remote-token") && stripped.contains(".vela")
    }

    /// 动界面的只有「弹一条通知 / 对话框」的 osascript:文字里提到 Vela 不算点名操作它
    private static func onlyShowsNotices(_ command: String) -> Bool {
        if command.contains("<<") { return false }
        let driving = ExecutedCommands.list(command).filter { ScriptCommand.drivesUI($0.joined(separator: " ")) }
        return !driving.isEmpty && driving.allSatisfy(isNotice)
    }

    private static func isNotice(_ words: [String]) -> Bool {
        let arguments = Array(words.dropFirst())
        guard words.first.map(CommandSegment.name) == "osascript", !arguments.isEmpty, arguments.count % 2 == 0 else {
            return false
        }
        return stride(from: 0, to: arguments.count, by: 2).allSatisfy { index in
            arguments[index] == "-e"
                && arguments[index + 1].range(of: noticeScript, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    /// 整段只能是一句 display notification / dialog:值是字面字符串(或数字、图标名),空白不含换行
    private static let noticeScript: String = {
        // 反斜杠、换行、shell 会展开的字符都不许进字符串
        let text = #""[^"\\\r\n$`]*""#
        let gap = #"[ \t]*"#
        let list = #"\{\#(gap)\#(text)(\#(gap),\#(gap)\#(text))*\#(gap)\}"#
        let value = #"(\#(text)|\#(list)|\d+|note|stop|caution)"#
        let names = "with title|subtitle|sound name|buttons|default button|cancel button|default answer|with icon|giving up after"
        let option = #"(\#(gap),?\#(gap)\b(\#(names))\b\#(gap)\#(value))"#
        return #"\A\#(gap)display[ \t]+(notification|dialog)\#(gap)\#(text)\#(option)*\#(gap)\z"#
    }()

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
            guard ["write", "delete", "import", "rename"].contains(call.verb) else { return false }
            return call.domain.map(isOwnDomain) == true || namesOwnKeys(arguments)
        case "plutil":
            let writes = ["-replace", "-insert", "-remove", "-convert", "-extract"]
            return arguments.contains(where: writes.contains) && arguments.contains(where: isOwnDomain)
        case "plistbuddy":
            // 只有 `-c Print` 是读;不带 `-c` 是从标准输入读指令,当写
            let commands = arguments.indices.filter { arguments[$0] == "-c" }.compactMap { index in
                arguments.dropFirst(index + 1).first
            }
            let reads = !commands.isEmpty && commands.allSatisfy { $0.lowercased().split(separator: " ").first == "print" }
            return !reads && arguments.contains(where: isOwnDomain)
        default:
            return false
        }
    }

    /// 权限一类的键都以 `vela.` 开头,写进哪个域都不行;`-app Vela` 就是 Vela 的域
    private static func namesOwnKeys(_ arguments: [String]) -> Bool {
        if arguments.contains(where: { $0.lowercased().hasPrefix("vela.") }) { return true }
        return zip(arguments, arguments.dropFirst()).contains { option, app in
            option == "-app" && ["vela", "vela.app"].contains(CommandSegment.name(app))
        }
    }

    /// 界面脚本的引号里点名 Vela 或它的放行按钮;路径里的 Vela 不算(仓库目录就叫这个)
    private static func namesOwnApp(_ command: String) -> Bool {
        let plain = command.replacingOccurrences(of: "\\", with: "")
        let idPattern = #"["']com\.gaozimeng\.vela["']"#
        if plain.range(of: idPattern, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        // 整词 Vela / Vela.app:前后接着路径、连字符的是文件名;`/Applications/Vela.app` 就是应用本身
        let name = #"(?<![\w/.-])vela(\.app)?(?![\w/.-])|/Applications/Vela\.app"#
        let buttons = "放行|本次一直同意|始终允许"
        return [#""[^"]*""#, #"'[^']*'"#].flatMap { matches($0, in: plain) }.contains { quoted in
            quoted.range(of: name, options: [.regularExpression, .caseInsensitive]) != nil
                || quoted.range(of: buttons, options: .regularExpression) != nil
        }
    }

    private static func matches(_ pattern: String, in text: String) -> [Substring] {
        var found: [Substring] = []
        var rest = Substring(text)
        while let range = rest.range(of: pattern, options: .regularExpression) {
            found.append(rest[range])
            rest = rest[range.upperBound...]
        }
        return found
    }
}
