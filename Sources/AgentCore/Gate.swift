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
        let typesNewline = call.name == "type_text"
            && (call.string("text")?.contains(where: \.isNewline) ?? false)
        if inTerminal, pressesEnter || typesNewline {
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
            return .confirm(ruleID: "\(Self.scriptRulePrefix)\(command)", reason: "执行命令?\(background)\n\(command)")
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
        return .confirm(ruleID: mcpToolRulePrefix + "\(parts.server)/\(parts.tool)",
                        reason: "调用 MCP 工具「\(parts.server) / \(parts.tool)」?同一件任务里这个工具只问一次\n参数:\(arguments)")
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
    static let namedRules = [("quit-app:", "退出应用"), ("run-shortcut:", "快捷指令"), (readImageRulePrefix, "读图文件夹")]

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

// MARK: - 放行与中间件

/// 用户对一次放行的回答(ADR-0025 起三态)。
public enum Approval: Sendable, Equatable {
    /// 拒绝 / 超时 / 运行被停止
    case denied
    /// 放行:这次运行内同一条规则不再问
    case allowed
    /// 始终允许:写进清单,以后对得上的调用都不再问
    case always
    /// 撤下:没人答,等的时候用户说了新的话(或话早已在等着读)。这个调用没有执行,这一轮不停
    case withdrawn
}

/// 向用户请求放行(面板按钮实现)。
public protocol Approving: Sendable {
    /// alwaysRule:这条规则能「始终允许」时它记进清单的样子;nil = 卡上不出「始终允许」
    func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval
}

/// 用户拒绝放行:中止整个任务(不是普通工具失败)。
public struct GateDenied: Error, Sendable, Equatable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}

/// 放行记忆:一次运行内放行过的规则集合(隔离单位是干活 Agent 的这次运行,ADR-0024 4.2 第 1 条;
/// 原 ADR-0014 的延续链已退役)。每次运行新建一个,编排层注入这次运行的执行器。
/// 锁保护的引用类型:编排层与 actor 执行器都要同步读写。
public final class ApprovalMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    public init() {}

    public func grant(_ ruleID: String) {
        lock.withLock { ids.insert(ruleID) }
    }

    public func hasGranted(_ ruleID: String) -> Bool {
        lock.withLock { ids.contains(ruleID) }
    }

    /// 清空。
    public func reset() {
        lock.withLock { ids.removeAll() }
    }

    /// 落盘快照与启动恢复。
    public var snapshot: Set<String> {
        lock.withLock { ids }
    }

    public func replaceAll(_ newIDs: Set<String>) {
        lock.withLock { ids = newIDs }
    }
}

/// 一次非直通的门控裁决(上报给会话记录,ADR-0020;pass 不报)。
public struct GateDecision: Sendable, Equatable, Codable {
    public enum Outcome: String, Sendable, Equatable, Codable {
        /// 用户点了放行(或始终允许,见 `always`)
        case approved
        /// 用户拒绝 / 超时
        case denied
        /// 等放行时会话被打断
        case cancelled
        /// 这次运行内放行过同一规则,直通
        case remembered
        /// 规则表直接拒(不问用户,失败结果回喂)
        case rejected
        /// 权限档是「自动放行」:没问就过(ADR-0025)
        case autoApproved
        /// 对上了「始终允许」清单:没问就过(ADR-0025)
        case alwaysAllowed
        /// 等放行时用户说了新的话,卡撤下,没有执行(2026-12-24)
        case withdrawn
    }

    public let callID: String
    public let tool: String
    /// 触发的规则(rejected 没有规则 id;alwaysAllowed 是清单里那一条的键)
    public let ruleID: String?
    public let reason: String
    public let outcome: Outcome
    /// 等用户决定的毫秒数(只有真的弹了放行才有)
    public let waitMs: Int?
    /// 用户点的是「始终允许」(只有 approved 时有;ADR-0025)
    public let always: Bool?

    public init(callID: String, tool: String, ruleID: String?, reason: String, outcome: Outcome, waitMs: Int? = nil,
                always: Bool? = nil) {
        self.callID = callID
        self.tool = tool
        self.ruleID = ruleID
        self.reason = reason
        self.outcome = outcome
        self.waitMs = waitMs
        self.always = always
    }
}

/// 门控中间件:规则表裁决 → 需要时请求放行 → 交给内层执行。
/// 默认自带新记忆 = 独立会话(ADR-0008 原语义);编排层注入共享记忆即跨运行保留放行。
/// `permissions`(ADR-0025):权限档与「始终允许」清单,每次裁决现读;nil = 不按档位、不套清单
/// (没接权限设置的装配)。
public actor GatedExecutor: ToolExecuting {
    public nonisolated let specs: [ToolSpec]
    private let inner: any ToolExecuting
    private let gate: any GateKeeping
    private let approver: any Approving
    private let frontmostBundleID: @Sendable () async -> String?
    private let memory: ApprovalMemory
    private let permissions: PermissionState?
    private let onDecision: @Sendable (GateDecision) async -> Void
    /// 正在等的放行,按规则:同一条规则同时来了几个调用时只问一次(ADR-0026 第 7 节),后到的等这一份的回答。
    /// 值是等的那些;没有在等的规则不在里面
    private var asking: [String: [CheckedContinuation<Approval, Never>]] = [:]

    public init(
        inner: any ToolExecuting,
        gate: any GateKeeping,
        approver: any Approving,
        frontmostBundleID: @escaping @Sendable () async -> String?,
        memory: ApprovalMemory = ApprovalMemory(),
        permissions: PermissionState? = nil,
        onDecision: @escaping @Sendable (GateDecision) async -> Void = { _ in }
    ) {
        self.specs = inner.specs
        self.inner = inner
        self.gate = gate
        self.approver = approver
        self.frontmostBundleID = frontmostBundleID
        self.memory = memory
        self.permissions = permissions
        self.onDecision = onDecision
    }

    public func execute(_ call: ToolCall) async throws -> ToolResult {
        let verdict = gate.verdict(for: call, frontmostBundleID: await frontmostBundleID())
        switch verdict {
        case .pass:
            break
        case .reject(let reason):
            await report(call, ruleID: nil, reason: reason, outcome: .rejected)
            return .failure(reason)
        case .confirm(let ruleID, let reason):
            // 自动放行档、对上「始终允许」清单的:不问就过(各记一笔,会话记录里分得清是怎么过的)。
            // 档位与清单一次拿齐:分两次拿,中间被改了就对不上是按哪一份放的行
            if let permissions {
                let settings = permissions.snapshot()
                if settings.mode == .autoApprove {
                    await report(call, ruleID: ruleID, reason: reason, outcome: .autoApproved)
                    break
                }
                if let matched = gate.alwaysMatch(ruleID: ruleID, allowed: settings.rules) {
                    await report(call, ruleID: matched, reason: reason, outcome: .alwaysAllowed)
                    break
                }
            }
            if memory.hasGranted(ruleID) {
                await report(call, ruleID: ruleID, reason: reason, outcome: .remembered)
                break
            }
            // 同一条规则已经在等(同一步里并行读同一个文件夹的几张图):不再各弹一张卡,等那一份的回答。
            // 那一份被拒,这个调用也按放行被拒收尾;运行被停止时照旧报取消
            if asking[ruleID] != nil {
                let answer = await withCheckedContinuation { asking[ruleID, default: []].append($0) }
                if Task.isCancelled {
                    await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason, outcome: .cancelled))
                    throw CancellationError()
                }
                if answer == .withdrawn {
                    await report(call, ruleID: ruleID, reason: reason, outcome: .withdrawn)
                    return .approvalWithdrawn
                }
                guard answer != .denied else { throw GateDenied(reason: reason) }
                await report(call, ruleID: ruleID, reason: reason, outcome: .remembered)
                break
            }
            // 先到的这一个在自己的任务里问:停止时放行照旧立刻以拒绝返回。问完(放行、被拒、取消)再放等的
            asking[ruleID] = []
            var settled = Approval.denied
            defer {
                for waiter in asking.removeValue(forKey: ruleID) ?? [] { waiter.resume(returning: settled) }
            }
            let asked = ContinuousClock.now
            // 这条规则不能始终允许、或这次运行不套清单的:卡上不出「始终允许」
            let rule = permissions == nil ? nil : gate.alwaysRule(for: ruleID)
            let answer = await approver.approve(reason: reason, alwaysRule: rule)
            let waitMs = asked.duration(to: .now).milliseconds
            // 等放行的时候运行被停了:记一笔就收尾。用户点的那下不作数——不记进运行内记忆,也不写清单,
            // 免得会话记录说「已始终允许」、清单里却没有
            if Task.isCancelled {
                await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                              outcome: .cancelled, waitMs: waitMs))
                throw CancellationError()
            }
            if answer == .withdrawn {
                await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                              outcome: .withdrawn, waitMs: waitMs))
                settled = .withdrawn
                return .approvalWithdrawn
            }
            guard answer != .denied else {
                await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                              outcome: .denied, waitMs: waitMs))
                throw GateDenied(reason: reason)
            }
            // 记下了再说「始终」:清单写进去之后才上报
            memory.grant(ruleID)
            let always = answer == .always && rule != nil
            if always, let rule { permissions?.allowAlways(rule.key) }
            await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                          outcome: .approved, waitMs: waitMs, always: always))
            settled = answer
        }
        return try await inner.execute(call)
    }

    private func report(_ call: ToolCall, ruleID: String?, reason: String, outcome: GateDecision.Outcome) async {
        await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason, outcome: outcome))
    }
}

extension Duration {
    /// 整毫秒(会话记录的计时字段统一用毫秒整数)。
    public var milliseconds: Int {
        Int(components.seconds) * 1_000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}
