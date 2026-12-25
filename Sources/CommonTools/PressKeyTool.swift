import AgentCore
import ComputerUse
import Foundation

/// press_key:按组合键(门控规则表盯终端 enter / ⌘Q,见 AgentCore 的 Rules/KeyRules.swift)。
/// 目标在后台时:全选直接设选区,带 ⌘ 的先按菜单里同一个快捷键,其余定向发给它。
public struct PressKeyTool: AgentTool {
    public let name = "press_key"
    public let description = "按组合键/热键(修饰键+主键),如 enter、cmd+a(全选)、delete(删除选中)、cmd+c。默认在后台做,目标应用不用在前台"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "key", description: "键名,如 enter/esc/tab/delete/space/a-z/0-9/f1-f5 或组合 cmd+c、cmd+q、ctrl+shift+tab"),
        foregroundParam,
    ]

    private let poster: EventSynthesizing
    private let foreground: ForegroundGuard
    private let background: any BackgroundActing

    public init(poster: EventSynthesizing, foreground: ForegroundGuard = .inactive,
                background: any BackgroundActing = NoBackgroundActions()) {
        self.poster = poster
        self.foreground = foreground
        self.background = background
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let key = nonEmpty(call.string("key")) else {
            return .failure("press_key 缺少键名")
        }
        guard let chord = KeyChord.parse(key) else {
            return .failure("键名不认识:\(key)(支持字母/数字/enter/esc/tab/delete/space/方向键/F1-F5 + cmd/ctrl/alt/shift 修饰)")
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        if ForegroundRequest.isRequested(call) {
            if let refusal = secureInputRefusal { return refusal }
            if let refusal = await foreground.prepare() { return refusal } // 参数与权限都过了才切前台
            return await pressInFront(key)
        }
        switch await foreground.route() {
        case .refused(let refusal):
            return refusal
        case .front:
            if let refusal = secureInputRefusal { return refusal }
            return await pressInFront(key)
        case .background(let app):
            return await pressInBackground(key, chord: chord, pid: app.pid)
        }
    }

    /// 票 A-3:Secure Input 期间合成键盘被系统丢弃,诚实拒绝(这类输入请用户自己来)
    private var secureInputRefusal: ToolResult? {
        guard poster.secureInputActive else { return nil }
        return ToolResult(effect: .rejected, detail: "系统安全输入开启中(可能有密码框持有焦点),按键会被系统丢弃;这类输入请让用户自己来")
    }

    private func pressInFront(_ key: String) async -> ToolResult {
        let ok = await poster.pressKeyChord(key)
        // CGEvent 无回执 → delivered;序列中途失败(修饰键已按下等)可能已部分上屏 → uncertain(评审 A-2 P2-2)
        return ok ? ToolResult(effect: .delivered, detail: "已按 \(key)")
            : ToolResult(ok: false, detail: "按键发送失败:\(key)", effect: .uncertain)
    }

    /// 会往框里放字的键:不带 ⌘ / ⌃ 的字母、数字、空格,以及粘贴
    static func insertsText(_ chord: KeyChord.Parsed) -> Bool {
        guard let main = chord.mainKeyCode else { return false }
        if chord.modifiers.contains(.command) { return main == KeyChord.letterKeys["v"] }
        guard !chord.modifiers.contains(.control) else { return false }
        return main == KeyChord.namedKeys["space"] || KeyChord.letterKeys.values.contains(main)
            || KeyChord.digitKeys.values.contains(main)
    }

    private func pressInBackground(_ key: String, chord: KeyChord.Parsed, pid: pid_t) async -> ToolResult {
        if Self.insertsText(chord), await background.focusedIsSecure(pid: pid) {
            return ToolResult(effect: .rejected, detail: "没有执行:焦点在密码框上,不往里输入;这类输入请让用户自己来")
        }
        if chord.modifiers == [.command], chord.mainKeyCode == KeyChord.letterKeys["a"],
           let selected = await background.selectAll(pid: pid) {
            return selected
        }
        if chord.modifiers.contains(.command), let pressed = await background.pressMenuShortcut(key, pid: pid) {
            return pressed
        }
        if let refusal = secureInputRefusal { return refusal }
        guard await poster.targetedKeyChord(key, pid: pid) else {
            return ToolResult(effect: .rejected,
                              detail: "没有执行:后台发不了 \(key)。先换个办法(比如点界面上对应的按钮);确实只能前台做,才带 foreground=true")
        }
        return ToolResult(effect: .delivered,
                          detail: "已在后台发送 \(key)(没有回执:看下一轮观察确认;没生效就换界面上的按钮,确实只能前台才带 foreground=true)")
    }
}
