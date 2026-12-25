import Foundation

// MARK: - 要前台(ADR-0015 第 6 条)

/// 这次调用是不是明说要前台。门控与工具共用这一处(理由同 `KeyChord`:各自理解参数 = 绕过门控)。
/// 点击看 `move_cursor`(真鼠标),打字、按键、滚动看 `foreground`;其余工具没有前台这回事
public enum ForegroundRequest {
    public static func isRequested(_ call: ToolCall) -> Bool {
        let key: String
        switch call.name {
        case "click": key = "move_cursor"
        case "type_text", "press_key", "scroll": key = "foreground"
        default: return false
        }
        if call.bool(key) == true { return true }
        return call.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
    }
}

/// 要前台的调用要放行。与规则表分开一层(两层门控):同一个调用两条规则各问各的,一条放行过不能替另一条。
/// 放行记忆按应用:同一次运行里在同一个应用上的前台操作只问一次
public struct ForegroundGateKeeper: GateKeeping {
    /// 规则 id 前缀;后面是应用名(取不到应用名时为空,那种不给「始终允许」)
    static let rulePrefix = "foreground:"

    private let appName: @Sendable () -> String?

    /// appName: 这次调用落点应用的名字(在落点解析绑定的那次调用里读)
    public init(appName: @escaping @Sendable () -> String?) {
        self.appName = appName
    }

    public func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        guard ForegroundRequest.isRequested(call) else { return .pass }
        let name = appName()?.trimmingCharacters(in: .whitespaces) ?? ""
        // 名字进卡与规则 id:带换行/不可见字符、过长的直接拒(与 quit_app 同理),不让用户对着看不全的名字点放行
        guard !RuleTableGateKeeper.hasHiddenCharacters(name) else {
            return .reject(reason: "应用名里有换行或不可见字符,面板无法如实展示,已拒绝")
        }
        guard name.count <= RuleTableGateKeeper.maxNameLength else { return .reject(reason: "应用名过长,面板无法如实展示,已拒绝") }
        let target = name.isEmpty ? "要操作的应用" : "「\(name)」"
        let reason = "把\(target)切到前台\(Self.action(of: call))?会占用你的键盘鼠标;放行后这次任务里在这个应用上的前台操作不再问"
        return .confirm(ruleID: Self.rulePrefix + name, reason: reason)
    }

    public func alwaysRule(for ruleID: String) -> AlwaysRule? {
        RuleTableGateKeeper().alwaysRule(for: ruleID)
    }

    public func alwaysMatch(ruleID: String, allowed: Set<String>) -> String? {
        RuleTableGateKeeper().alwaysMatch(ruleID: ruleID, allowed: allowed)
    }

    private static func action(of call: ToolCall) -> String {
        switch call.name {
        case "click": "用真鼠标点击"
        case "type_text": "打字"
        case "press_key": "按键"
        default: "滚动"
        }
    }
}
