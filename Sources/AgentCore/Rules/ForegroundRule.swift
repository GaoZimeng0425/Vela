import Foundation

// MARK: - 要前台(ADR-0015 第 6 条)

/// 这次调用是不是明说要前台。门控与工具共用这一处(理由同 `KeyChord`:各自理解参数 = 绕过门控)。
/// 点击看 `move_cursor`(真鼠标),打字、按键、滚动看 `foreground`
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

/// 要前台的调用要同意:整类一份(不分应用),一场对话只问一次,拒绝也记住。
/// open_app 带到前面也归这里:还没动过手时带到前面是用户直接要的(「打开微信」),不问,
/// 但从此对那个应用动手要同意(`ShownMark`,全机一份,由 open_app 记);动过手之后再带到前面要同意。
/// 「动没动过手」每条执行器链记一份
public struct ForegroundRule: GateRule {
    static let key = "foreground"
    static let scope = "任何应用的前台操作"

    private let shown: ShownMark
    private let hands = Hands()

    /// 这条链上动过手没有(点、打字、按键、滚动走到过门控就算,成没成不论)
    private final class Hands: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        var acted: Bool { lock.withLock { used } }
        func note() { lock.withLock { used = true } }
    }

    private static let actionTools: Set<String> = ["click", "type_text", "press_key", "scroll"]

    private static let denied = "用户不让用前台,这一步没有执行。改用后台做法;后台做不了就收口,说明差哪一步。"
    private static let deniedShown = "用户不让用前台,这一步没有执行。它正在用户眼前,等他切走,或收口说明。"
    private static let deniedShow = "用户不让用前台,没有带到前面。不带 show 用 open_app 在后台打开。"

    public init(shown: ShownMark = ShownMark()) {
        self.shown = shown
    }

    /// 前台用在哪个应用上(告诉用户用);脚本说不出是哪个
    static func appName(for call: ToolCall, in scene: GateScene) -> String? {
        if call.name == "run_script" { return nil }
        let raw = ForegroundRequest.wantsShow(call) ? call.string("name")?.trimmingCharacters(in: .whitespaces) : scene.appName
        let name = AppName.clean(raw)
        return name.isEmpty ? nil : name
    }

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        let mark = shown.current() // 每次裁决都看一眼:用户切走过就清掉
        if ForegroundRequest.wantsShow(call) { return show(call) }
        if call.name == "run_script" { return script(call) }
        guard Self.actionTools.contains(call.name) else { return .pass }
        hands.note()
        let requested = ForegroundRequest.isRequested(call)
        guard requested || lands(on: mark, scene.appPID) else { return .pass }
        var name = AppName.clean(scene.appName)
        if name.isEmpty, let marked = scene.appPID.flatMap({ mark?.apps[$0] }) { name = AppName.clean(marked) }
        return ask(name, refusal: requested ? Self.denied : Self.deniedShown)
    }

    private func script(_ call: ToolCall) -> GateJudgement {
        guard let command = ScriptCommand.text(of: call),
              ScriptCommand.needsForeground(command) || ScriptCommand.opensInFront(command) else { return .pass }
        return .ask([Self.item(question: "这个脚本要用前台,会占用你的键盘鼠标,同意后这场对话里不再问", refusal: Self.denied)])
    }

    /// 这次动作是不是落在带到前面过的应用上
    private func lands(on mark: ShownMark.Value?, _ pid: pid_t?) -> Bool {
        guard let mark else { return false }
        if let pid, mark.apps[pid] != nil { return true }
        return mark.unknown && shown.mayBeShown(pid)
    }

    /// 名字取调用参数里的(落点应用是上一个目标,不是要打开的这个)
    private func show(_ call: ToolCall) -> GateJudgement {
        let raw = call.string("name")?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !raw.isEmpty, hands.acted else { return .pass } // 缺名字的由工具自己报
        return ask(AppName.clean(raw), refusal: Self.deniedShow)
    }

    /// 名字进卡:认不出、带换行/不可见字符、过长的直接拒
    private func ask(_ name: String, refusal: String) -> GateJudgement {
        guard !name.isEmpty else { return .reject("认不出要操作的是哪个应用,没法请你放行,已拒绝") }
        guard !GateText.hasHiddenCharacters(name) else { return .reject("应用名里有换行或不可见字符,面板无法如实展示,已拒绝") }
        guard name.count <= GateText.maxNameLength else { return .reject("应用名过长,面板无法如实展示,已拒绝") }
        return .ask([Self.item(question: "要用前台操作「\(name)」吗?会占用你的键盘鼠标,同意后这场对话里不再问", refusal: refusal)])
    }

    private static func item(question: String, refusal: String) -> GateAsk {
        GateAsk(ruleID: key, kind: GateClass(key: key, scope: scope), always: AlwaysRule(key: key, scope: scope),
                question: question, refusal: refusal)
    }
}
