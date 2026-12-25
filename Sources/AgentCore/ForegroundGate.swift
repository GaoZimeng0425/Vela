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
        return isOn(call, key)
    }

    /// open_app 要不要带到前面(同样是门控与工具共用)
    public static func wantsShow(_ call: ToolCall) -> Bool {
        call.name == "open_app" && isOn(call, "show")
    }

    private static func isOn(_ call: ToolCall, _ key: String) -> Bool {
        if call.bool(key) == true { return true }
        return call.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
    }
}

/// 要前台的调用要放行。与规则表分开一层(两层门控):同一个调用两条规则各问各的,一条放行过不能替另一条。
/// 放行记忆按应用:同一次运行里在同一个应用上的前台操作只问一次。
/// open_app 带到前面也归这里,「带到前面」与「动手操作」在一次运行里只能免审一样:还没动过手时带到前面是用户直接要的
/// (「打开微信」),不问,但从此对那个应用动手要放行;动过手之后再带到前面要放行。
/// 否则先把应用弄到前面,打字按键就没有卡了。这些状态每条执行器链记一份
public struct ForegroundGateKeeper: GateKeeping {
    /// 规则 id 前缀;后面是应用名
    static let rulePrefix = "foreground:"

    private let appName: @Sendable () -> String?
    private let hands = Hands()

    /// 这条链上动过手没有(点、打字、按键、滚动走到过门控就算,成没成不论),以及动手前带到前面过哪些应用
    private final class Hands: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        /// 刚带到前面、还没认出它的落点名
        private var pending = false
        private var shown: Set<String> = []

        var acted: Bool { lock.withLock { used } }

        func note() { lock.withLock { used = true } }

        func showed() { lock.withLock { pending = true } }

        /// name 是此刻任务目标的落点名:带到前面之后第一次读到的就是它
        func learn(_ name: String) {
            lock.withLock {
                guard pending, !name.isEmpty else { return }
                shown.insert(name)
                pending = false
            }
        }

        /// 标记跟着应用走:之后换了目标不问,换回来还问(open_app 换个叫法打开同一个应用清不掉)
        func wasShown(_ name: String) -> Bool { lock.withLock { pending || shown.contains(name) } }
    }

    private static let actionTools: Set<String> = ["click", "type_text", "press_key", "scroll"]

    /// appName: 这次调用落点应用的名字(在落点解析绑定的那次调用里读)
    public init(appName: @escaping @Sendable () -> String?) {
        self.appName = appName
    }

    public func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        let acting = Self.actionTools.contains(call.name)
        let name = AppName.clean(appName())
        // 带 ref 的动作按元素属主走,读到的不一定是任务目标
        if !acting || (call.string("ref") ?? "").isEmpty { hands.learn(name) }
        if ForegroundRequest.wantsShow(call) { return show(call) }
        guard acting else { return .pass }
        hands.note()
        let requested = ForegroundRequest.isRequested(call)
        guard requested || hands.wasShown(name) else { return .pass }
        if let refusal = Self.undisplayable(name) { return refusal }
        let question = requested
            ? "把「\(name)」切到前台\(Self.action(of: call))?会占用你的键盘鼠标"
            : "在前台操作「\(name)」?它刚被带到前面,接下来的操作会直接落在你眼前"
        return .confirm(ruleID: Self.rulePrefix + name, reason: question + ";放行后这次任务里在这个应用上的前台操作不再问")
    }

    /// 名字取调用参数里的(落点应用是上一个目标,不是要打开的这个)
    private func show(_ call: ToolCall) -> Verdict {
        let raw = call.string("name")?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !raw.isEmpty else { return .pass } // 缺名字的由工具自己报
        guard hands.acted else {
            hands.showed()
            return .pass
        }
        let name = AppName.clean(raw)
        if let refusal = Self.undisplayable(name) { return refusal }
        return .confirm(ruleID: Self.rulePrefix + name,
                        reason: "把「\(name)」带到前面?会打断你正在做的事;放行后这次任务里在这个应用上的前台操作不再问")
    }

    /// 名字进卡与规则 id:带换行/不可见字符、过长的直接拒(与 quit_app 同理),不让用户对着看不全的名字点放行
    private static func undisplayable(_ name: String) -> Verdict? {
        guard !name.isEmpty else { return .reject(reason: "认不出要操作的是哪个应用,没法请你放行,已拒绝") }
        guard !RuleTableGateKeeper.hasHiddenCharacters(name) else {
            return .reject(reason: "应用名里有换行或不可见字符,面板无法如实展示,已拒绝")
        }
        guard name.count <= RuleTableGateKeeper.maxNameLength else { return .reject(reason: "应用名过长,面板无法如实展示,已拒绝") }
        return nil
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
