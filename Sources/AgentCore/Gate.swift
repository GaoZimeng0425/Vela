import Foundation

// MARK: - 规则表(ADR-0008:默认直通,前置规则表触发 confirm)

/// 门控裁决。
public enum Verdict: Sendable, Equatable {
    case pass
    /// 需要用户放行(reason 面板展示;ruleID 供会话内同类放行记忆)
    case confirm(ruleID: String, reason: String)
    /// 无法放行(比如面板没法如实展示的命令):不问用户,以失败结果回喂,大脑自行改道
    case reject(reason: String)
}

/// 门控判定(纯函数,可单测)。
public protocol GateKeeping: Sendable {
    func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict
    /// 这条规则记进「始终允许」清单的样子(ADR-0025);nil = 这条规则不给「始终允许」,卡上不出这个按钮
    func alwaysRule(for ruleID: String) -> AlwaysRule?
    /// 这次调用对不对得上清单;对得上返回清单里那一条的键
    func alwaysMatch(ruleID: String, allowed: Set<String>) -> String?
}

extension GateKeeping {
    /// 默认按规则 id 原样记、原样比;规则表对 run_script 按命令头记(见 `RuleTableGateKeeper`)。
    /// 这两个是协议的正式要求:执行器拿的是 `any GateKeeping`,写在扩展里不进协议的话不会动态派发,
    /// 规则表自己的实现就永远不会被调到(2026-12-14 测试抓到过)
    public func alwaysRule(for ruleID: String) -> AlwaysRule? {
        AlwaysRule(key: ruleID, scope: ruleID)
    }

    public func alwaysMatch(ruleID: String, allowed: Set<String>) -> String? {
        allowed.contains(ruleID) ? ruleID : nil
    }
}

/// 规则表:终端回车(含带换行的打字)/ 任意 ⌘Q / run_shortcut / run_script / quit_app / read_image / MCP 工具。
public struct RuleTableGateKeeper: GateKeeping {
    /// 终端类 bundle id(集成终端的编辑器也算)。
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.todeskg.iterm2",
        "dev.warp.Warp-Stable",
        "dev.zap.Zap",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.mitchellh.ghostty",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor(集成终端)
    ]

    /// 回车键位:Return / 小键盘 Enter
    static let returnKeyCodes: Set<UInt8> = [0x24, 0x4C]
    /// 终端里等同回车的 ctrl 组合:ctrl+m(CR)、ctrl+j(LF)、ctrl+o(bash 执行并取下一行)
    static let controlEnterKeyCodes: Set<UInt8> = [0x2E, 0x26, 0x1F]

    public init() {}

    public func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        // 按键按**解析后的语义**判(与 press_key 发事件用同一个 KeyChord):
        // 字符串比对会被修饰键/空白变体绕过(shift+enter、ctrl+m、"enter\t"…)
        let chord = call.name == "press_key" ? call.string("key").flatMap(KeyChord.parse) : nil
        let inTerminal = frontmostBundleID.map(Self.terminalBundleIDs.contains) ?? false
        // 规则 1:终端上的回车(任意修饰键)或等效 ctrl 组合;
        // 规则 4:往终端打带换行的文字,效果同回车——共用一条规则,放行一次本会话都过
        let pressesEnter = chord.map(Self.isEnterLike) ?? false
        // 别的控制字符同样能执行命令(^O、^J、^M、ESC 序列……)
        let typesControl = call.name == "type_text"
            && TypedText.hasControlCharacters(call.string("text") ?? "", allowingTab: true)
        if inTerminal, pressesEnter || typesControl {
            return .confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?")
        }
        // 规则 2:任意带 ⌘ 的 Q(⌘Q 退出应用、⇧⌘Q 注销)
        if let chord, chord.modifiers.contains(.command), chord.mainKeyCode == KeyChord.letterKeys["q"] {
            return .confirm(ruleID: "cmd-q", reason: "⌘Q 会退出当前应用,确认吗?")
        }
        // 规则 3:快捷指令可含「运行 Shell 脚本」,能力等价执行命令;规则 id 与放行记忆按快捷指令名(ADR-0025:
        // 原先所有快捷指令共用一个 id,给一条点「始终允许」等于全部放开)。
        // 名字进面板与规则 id:缺名字、过长、带换行/不可见字符的直接拒(与 quit_app 同理),不让用户对着看不全的名字点放行
        if call.name == "run_shortcut" {
            guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
                return .reject(reason: "run_shortcut 缺少快捷指令名")
            }
            guard !Self.hasHiddenCharacters(name) else {
                return .reject(reason: "快捷指令名里有换行或不可见字符,面板无法如实展示,已拒绝")
            }
            guard name.count <= Self.maxNameLength else { return .reject(reason: "run_shortcut 快捷指令名过长") }
            return .confirm(ruleID: "run-shortcut:\(name)", reason: "快捷指令「\(name)」可能包含 Shell 脚本等动作,放行执行?")
        }
        // 规则 6:退出应用(与 ⌘Q 同理);放行记忆按应用名(同一应用本链只问一次,换一个重问)。
        // 名字进面板与规则 id:缺名字、过长、带换行/不可见字符的直接拒,不让用户对着看不全的名字点放行
        if call.name == "quit_app" {
            guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
                return .reject(reason: "quit_app 缺少应用名")
            }
            guard !Self.hasHiddenCharacters(name) else { return .reject(reason: "应用名里有换行或不可见字符,面板无法如实展示,已拒绝") }
            guard name.count <= Self.maxNameLength else { return .reject(reason: "quit_app 应用名过长") }
            return .confirm(ruleID: "quit-app:\(name.lowercased())", reason: "退出「\(name)」?有未保存内容时应用会自己提示保存")
        }
        // 规则 7:把图片文件发给视觉模型(read_image)要放行;放行记忆按图片所在文件夹(解析过符号链接的真实路径),
        // 同一文件夹一次运行只问一次,可「始终允许」。路径不收的、显示不下或带不可见字符的直接拒
        if call.name == "read_image" { return Self.readImageVerdict(call) }
        // 规则 5:shell 命令每条都要放行,面板展示完整命令;放行记忆按命令(同一条本会话只问一次,换一条重问)。
        // 面板没法完整如实展示的命令(空 / 超长 / 含不可见字符)直接拒绝,不让用户对着看不全的命令点放行
        if call.name == "run_script" {
            guard let command = ScriptCommand.text(of: call) else { return .reject(reason: "run_script 缺少命令") }
            if let problem = ScriptCommand.undisplayableReason(command) { return .reject(reason: problem) }
            // 放后台的(命令活到这次任务结束)在卡上写明:用户看到的就是将要发生的。规则 id 不变,放行记忆照旧按命令原文
            let background = call.bool("background") == true ? "(放后台,这次任务结束才终止)" : ""
            let interface = ScriptCommand.needsForeground(command) ? "(会操作界面,必要时先把目标应用切到前台)" : ""
            return .confirm(ruleID: "\(Self.scriptRulePrefix)\(command)", reason: "执行命令?\(background)\(interface)\n\(command)")
        }
        // 规则 8:MCP 工具(ADR-0018 第 5 条)。server 是外部程序,它自报的「只读」不可信,所以每个工具都要放行;
        // 放行记忆按 server 加工具记:同一件任务里同一个工具只问一次,换参数不重问。不给「始终允许」
        // (2026-12-17 拍板:同一个工具换个参数就能删文件,范围说不清,见 `alwaysRule`)。
        // 参数原文上卡,用户看到了什么就放行什么:显示不下或带不可见字符的直接拒,不让用户对着看不全的参数点放行
        if MCPToolName.isMCP(call.name) { return Self.mcpToolVerdict(call) }
        return .pass
    }

    /// MCP 工具那条规则的 id 前缀;后面是 `<server>/<tool>`
    static let mcpToolRulePrefix = "mcp-tool:"

    static func mcpToolVerdict(_ call: ToolCall) -> Verdict {
        guard let parts = MCPToolName.split(call.name) else {
            return .reject(reason: "MCP 工具名不合规范:\(call.name)")
        }
        let arguments = call.arguments.prettyEncoded()
        if arguments.count > ScriptCommand.maxCharacters {
            return .reject(reason: "MCP 工具的参数太长(\(arguments.count) 字,上限 \(ScriptCommand.maxCharacters)),"
                + "放行卡无法完整展示;请拆成几次调用")
        }
        // 换行都是缩进排出来的(字符串里的换行按 JSON 写成 \n 两个字符),查不可见字符时先去掉;
        // emoji 序列、文字正字法里连接两边的零宽字符不算(见 hasHiddenCharactersInText)
        if hasHiddenCharactersInText(arguments.replacingOccurrences(of: "\n", with: "")) {
            return .reject(reason: "MCP 工具的参数里有不可见或双向控制字符,放行卡显示会与实际执行不一致,已拒绝")
        }
        // 插件的动作与工具用的是同一个前缀(ADR-0045);mcp.json 里不许有 plugin_ 开头的名字
        let asking = parts.server.hasPrefix("plugin_")
            ? "让插件「\(parts.server.dropFirst("plugin_".count))」做「\(parts.tool)」" : "调用 MCP 工具「\(parts.server) / \(parts.tool)」"
        return .confirm(ruleID: mcpToolRulePrefix + "\(parts.server)/\(parts.tool)",
                        reason: "\(asking)?同一件任务里这个工具只问一次\n参数:\(arguments)")
    }

    static func isEnterLike(_ chord: KeyChord.Parsed) -> Bool {
        guard let main = chord.mainKeyCode else { return false }
        return returnKeyCodes.contains(main)
            || (chord.modifiers.contains(.control) && controlEnterKeyCodes.contains(main))
    }

    /// 名字长度上限(应用名、快捷指令名):面板一行放得下
    static let maxNameLength = 80

    /// 图片路径长度上限:一条路径用不着更长,不跟着命令的上限走
    static let maxPathLength = 400

    /// read_image 那条规则的 id 前缀;后面是图片所在文件夹的真实路径
    static let readImageRulePrefix = "read-image:"

    static func readImageVerdict(_ call: ToolCall) -> Verdict {
        let raw = call.string("file") ?? ""
        let url: URL
        switch ImageFilePath.resolve(raw) {
        case .invalid(let reason): return .reject(reason: reason)
        case .file(let resolved): url = resolved
        }
        let path = url.path
        guard !hasHiddenCharacters(raw), !hasHiddenCharacters(path) else {
            return .reject(reason: "图片路径里有换行或不可见字符,放行卡无法如实展示,已拒绝")
        }
        guard path.count <= maxPathLength else {
            return .reject(reason: "图片路径太长(\(path.count) 字,上限 \(maxPathLength)),放行卡无法完整展示,已拒绝")
        }
        let folder = url.deletingLastPathComponent().path
        return .confirm(ruleID: readImageRulePrefix + folder,
                        reason: "把这张图片发给视觉模型识别?同一文件夹这次任务不再问\n\(path)")
    }

    /// 格式字符(零宽、双向覆盖等)与换行、段落分隔符:面板显示会与实际不一致
    static func hasHiddenCharacters(_ name: String) -> Bool {
        name.unicodeScalars.contains {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }

    /// 同上,但放行「只用来连接两边可见字符」的那几种格式字符:emoji 序列里的零宽连接符(👨‍👩‍👧)、旗帜里的 tag 字符、
    /// 文字之间的零宽禁连(波斯语、天城文等的正字法)。它们在面板上随两边的字符一起如实显示,不藏东西。
    /// 单独出现的(夹在空白、标点之间,或连着另一个格式字符)照旧算。给自由文本(工具参数)用;名字那类短的照旧从严
    static func hasHiddenCharactersInText(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var visible = String.UnicodeScalarView()
        for index in scalars.indices where !joinsNeighbors(scalars, index) { visible.append(scalars[index]) }
        return hasHiddenCharacters(String(visible))
    }

    /// 第 `index` 个字符是不是只用来连接两边的可见字符(见上)
    private static func joinsNeighbors(_ scalars: [Unicode.Scalar], _ index: Int) -> Bool {
        let scalar = scalars[index]
        guard scalar.properties.generalCategory == .format else { return false }
        func isEmoji(_ offset: Int) -> Bool {
            let position = index + offset
            guard scalars.indices.contains(position) else { return false }
            let scalar = scalars[position]
            // 数字、#、* 也带 Emoji 属性(给按键 emoji 用的),正文里常见,不算 emoji 那一侧;
            // 变体选择符跟在 emoji 后面(❤️、🏳️),本身不带 Emoji 属性,却算 emoji 那一侧
            let plainText = scalar.properties.generalCategory == .decimalNumber || scalar.value == 0x23 || scalar.value == 0x2A
            let selector = scalar.value == 0xFE0F || scalar.value == 0xFE0E
            return !plainText && (scalar.properties.isEmoji || selector)
        }
        func isLetter(_ offset: Int) -> Bool {
            let position = index + offset
            guard scalars.indices.contains(position) else { return false }
            return [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter]
                .contains(scalars[position].properties.generalCategory)
        }
        switch scalar.value {
        case 0x200D: return isEmoji(-1) && isEmoji(1) // 零宽连接符:emoji 序列(家庭、亲吻、彩虹旗)
        case 0x200C: return isLetter(-1) && isLetter(1) // 零宽禁连:文字的正字法
        case 0xE0020...0xE007F: // tag 字符:旗帜的 emoji tag 序列(黑旗 + 一串 tag + 取消 tag)
            var start = index
            while start > 0, (0xE0020...0xE007F).contains(scalars[start - 1].value) { start -= 1 }
            var end = index + 1
            while end < scalars.count, (0xE0020...0xE007F).contains(scalars[end].value) { end += 1 }
            return start > 0 && scalars[start - 1].value == 0x1F3F4 && scalars[end - 1].value == 0xE007F
        default: return false
        }
    }
}

// MARK: - 始终允许(ADR-0025):规则表各条规则记成什么、怎么对

extension RuleTableGateKeeper {
    /// 规则表里 run_script 那条规则的 id 前缀;后面是命令原文(规则 id)或命令头(清单里的键)
    static let scriptRulePrefix = "run-script:"

    public func alwaysRule(for ruleID: String) -> AlwaysRule? {
        if ruleID.hasPrefix(Self.scriptRulePrefix) {
            return ScriptHead.rule(String(ruleID.dropFirst(Self.scriptRulePrefix.count)))
        }
        for (prefix, kind) in Self.namedRules where ruleID.hasPrefix(prefix) {
            let name = String(ruleID.dropFirst(prefix.count))
            return name.isEmpty ? nil : AlwaysRule(key: ruleID, scope: "\(kind)「\(name)」")
        }
        return Self.keyRules[ruleID].map { AlwaysRule(key: ruleID, scope: $0) }
    }

    public func alwaysMatch(ruleID: String, allowed: Set<String>) -> String? {
        if ruleID.hasPrefix(Self.scriptRulePrefix) {
            guard let rule = alwaysRule(for: ruleID), allowed.contains(rule.key) else { return nil }
            return rule.key
        }
        return alwaysRule(for: ruleID) != nil && allowed.contains(ruleID) ? ruleID : nil
    }

    /// 不带参数的几条按键规则 → 「始终允许」管什么的说明
    static let keyRules: [String: String] = [
        "terminal-enter": "在终端里按回车",
        "cmd-q": "⌘Q 退出应用",
    ]

    /// 带对象的几类规则:规则 id 前缀 → 种类(后面是应用名 / 快捷指令名 / 图片所在文件夹)。
    /// MCP 工具那条(`mcpToolRulePrefix`)故意不在里面:它不给「始终允许」,清单里也不会有它的键
    static let namedRules = [(ForegroundGateKeeper.rulePrefix, "前台操作"), ("quit-app:", "退出应用"), ("run-shortcut:", "快捷指令"), (readImageRulePrefix, "读图文件夹")]

    /// 清单里的键怎么给人看(审批卡与设置页共用):种类 + 对象。不认识的键原样给
    public static func describe(_ key: String) -> AlwaysRuleLabel {
        for (prefix, kind) in namedRules where key.hasPrefix(prefix) {
            return AlwaysRuleLabel(kind: kind, target: String(key.dropFirst(prefix.count)))
        }
        if key.hasPrefix(scriptRulePrefix) { return AlwaysRuleLabel(kind: "脚本", target: String(key.dropFirst(scriptRulePrefix.count))) }
        if let scope = keyRules[key] { return AlwaysRuleLabel(kind: "按键", target: scope) }
        return AlwaysRuleLabel(kind: "其他", target: key)
    }
}
