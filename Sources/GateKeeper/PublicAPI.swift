import Foundation

/// 确认门控(ADR-0009):默认直通,前置规则表触发 confirm。
/// 规则表纯数据可单测、可增量扩充;工具 schema 的 risk 字段只是静态兜底。
public enum Verdict: Sendable, Equatable {
    /// 直通执行
    case pass
    /// 需要用户放行(reason 面板展示;ruleID 供会话内同类放行记忆)
    case confirm(ruleID: String, reason: String)
}

/// 门控判定抽象(单测注入固定规则表;AgentFlow 调)。
public protocol GateKeeping: Sendable {
    /// 动作发出前过一遍。
    /// - Parameters:
    ///   - action: 待执行动作
    ///   - frontmostBundleID: 执行时的前台应用 bundle id(终端规则用)
    func verdict(for action: (tool: String, args: [String: String]), frontmostBundleID: String?) -> Verdict
}

/// v1 规则表(ADR-0009 初版两条):
/// 1. 终端类 app 上的 `enter` —— 防止替用户执行命令;
/// 2. 任意 `⌘Q` —— 退出应用动静太大。
/// `delete_selection` 直通(选择即显式意图)。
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
        "com.microsoft.VSCode",
    ]

    public init() {}

    public func verdict(
        for action: (tool: String, args: [String: String]),
        frontmostBundleID: String?
    ) -> Verdict {
        // 规则 1:终端上的回车
        if action.tool == "press_key",
           let key = action.args["key"]?.lowercased(),
           key == "enter" || key == "return",
           let bundle = frontmostBundleID,
           Self.terminalBundleIDs.contains(bundle) {
            return .confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?")
        }
        // 规则 2:任意 ⌘Q
        if action.tool == "press_key",
           let key = action.args["key"]?.lowercased().replacingOccurrences(of: " ", with: ""),
           key == "cmd+q" {
            return .confirm(ruleID: "cmd-q", reason: "⌘Q 会退出当前应用,确认吗?")
        }
        // 规则 3:run_shortcut(评审 I5:快捷指令可含"运行 Shell 脚本"动作,
        // 能力等价执行命令——ADR-0009 连终端回车都要 confirm,这里不能直通;
        // 会话内放行记忆兜底日常体验)
        if action.tool == "run_shortcut" {
            let name = action.args["name"] ?? "?"
            return .confirm(ruleID: "run-shortcut", reason: "快捷指令「\(name)」可能包含 Shell 脚本等动作,放行执行?")
        }
        return .pass
    }
}

/// 会话内放行记忆(ADR-0009:同类动作放行过一次,本会话自动放行;松开热键重置)。
@MainActor
public final class SessionGate {
    private var grantedRuleIDs: Set<String> = []

    public init() {}

    /// 该裁决是否已被本会话放行过。
    public func isGranted(_ verdict: Verdict) -> Bool {
        if case .confirm(let ruleID, _) = verdict { return grantedRuleIDs.contains(ruleID) }
        return true  // pass 恒放行
    }

    /// 用户点了一次「放行」:记住该规则。
    public func grant(_ verdict: Verdict) {
        if case .confirm(let ruleID, _) = verdict { grantedRuleIDs.insert(ruleID) }
    }

    /// 会话结束(热键松开):清空。
    public func reset() {
        grantedRuleIDs.removeAll()
    }
}
