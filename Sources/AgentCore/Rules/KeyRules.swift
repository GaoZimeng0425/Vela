import Foundation

/// 按键解析后的语义(与 press_key 发事件用同一个 KeyChord):
/// 字符串比对会被修饰键/空白变体绕过(shift+enter、ctrl+m、"enter\t"…)
enum GateKeys {
    /// 回车键位:Return / 小键盘 Enter
    static let returnKeyCodes: Set<UInt8> = [0x24, 0x4C]
    /// 终端里等同回车的 ctrl 组合:ctrl+m(CR)、ctrl+j(LF)、ctrl+o(bash 执行并取下一行)
    static let controlEnterKeyCodes: Set<UInt8> = [0x2E, 0x26, 0x1F]

    static func chord(of call: ToolCall) -> KeyChord.Parsed? {
        call.name == "press_key" ? call.string("key").flatMap(KeyChord.parse) : nil
    }

    static func isEnterLike(_ chord: KeyChord.Parsed) -> Bool {
        guard let main = chord.mainKeyCode else { return false }
        return returnKeyCodes.contains(main)
            || (chord.modifiers.contains(.control) && controlEnterKeyCodes.contains(main))
    }

    /// ⌘Q 一族(不挑别的修饰键)
    static func isCommandQ(_ chord: KeyChord.Parsed) -> Bool {
        chord.modifiers.contains(.command) && chord.mainKeyCode == KeyChord.letterKeys["q"]
    }
}

/// 终端上的回车(任意修饰键)、等效 ctrl 组合、往终端打带控制字符的字(换行同回车,^O、^J、ESC 序列也能执行命令)
public struct TerminalEnterRule: GateRule {
    /// 终端类 bundle id(集成终端的编辑器也算)
    public static let terminalBundleIDs: Set<String> = ([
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
    ] as Set<String>).union(editorBundleIDs)
    /// 带集成终端的编辑器:回车照问,打字认不出是进了终端还是代码,不过命令归类
    static let editorBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
    ]
    static let id = "terminal-enter"

    public init() {}

    static func isTerminal(_ bundleID: String?) -> Bool {
        bundleID.map(terminalBundleIDs.contains) ?? false
    }

    static func isEditor(_ bundleID: String?) -> Bool {
        editorBundleIDs.contains(bundleID ?? "")
    }

    /// 打进去的字整个就是命令的地方
    static func isShell(_ bundleID: String?) -> Bool {
        isTerminal(bundleID) && !editorBundleIDs.contains(bundleID ?? "")
    }

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        let enter = GateKeys.chord(of: call).map(GateKeys.isEnterLike) ?? false
        let control = call.name == "type_text"
            && TypedText.hasControlCharacters(call.string("text") ?? "", allowingTab: true)
        guard Self.isTerminal(scene.bundleID), enter || control else { return .pass }
        let kind = GateClass(key: Self.id, scope: "在终端里按回车")
        return .ask([GateAsk(ruleID: Self.id, kind: kind, always: kind.always,
                             question: "终端里按回车会执行命令,确认要执行吗?")])
    }
}

/// ⇧⌘Q(带不带 ⌥)是注销,每次都问,没有「始终允许」
public struct LogoutRule: GateRule {
    public init() {}

    static func isLogout(_ chord: KeyChord.Parsed) -> Bool {
        GateKeys.isCommandQ(chord) && chord.modifiers.contains(.shift)
    }

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard GateKeys.chord(of: call).map(Self.isLogout) == true else { return .pass }
        return .ask([GateAsk(ruleID: "logout", kind: GateClass(key: "logout", scope: "注销"),
                             question: "⇧⌘Q 会注销你的账户,确认吗?")])
    }
}

/// 其余带 ⌘ 的 Q:退出应用
public struct QuitKeyRule: GateRule {
    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard let chord = GateKeys.chord(of: call), GateKeys.isCommandQ(chord), !LogoutRule.isLogout(chord) else { return .pass }
        return .ask([GateAsk(ruleID: "cmd-q", kind: .quit, always: GateClass.quit.always,
                             question: "⌘Q 会退出当前应用,确认吗?")])
    }
}

extension GateClass {
    /// ⌘Q 与 quit_app 同一类
    static let quit = GateClass(key: "quit", scope: "退出任何应用")
}
