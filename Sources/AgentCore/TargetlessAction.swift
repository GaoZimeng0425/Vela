import Foundation

// MARK: - 不知道要操作谁(ADR-0015 第 6 条)

/// 会看屏幕的运行里还说不出要操作哪个应用时,不带 ref 的动作不执行:这时兜底会落到用户正在用的应用上。
/// 带 ref 的按元素属主走,不受影响。不看屏幕的运行(没有 `TaskTarget`)也不管
public enum TargetlessAction {
    /// nil = 可以往下走;非 nil = 这一步不执行,原样作为结果
    public static func refusal(for call: ToolCall) -> String? {
        guard let target = TaskTarget.current, target.app == nil, needsTarget(call) else { return nil }
        if let name = target.unknownName {
            return "请求打开了「\(name)」但没认出它的进程,不知道要操作哪个应用,没有执行——用 list_apps 看准确名字再 open_app"
        }
        return "这一轮还没看过屏幕,不知道要操作哪个应用,没有执行——要操作别的应用先用 open_app 指明(开着的也行,不会切前台);就是眼前这个,看过下一轮观察再做"
    }

    private static func needsTarget(_ call: ToolCall) -> Bool {
        // 按键不用 ref:带一个(哪怕失效的)编号不能当放行条件
        if call.name == "press_key" { return true }
        let ref = call.string("ref")?.trimmingCharacters(in: .whitespaces) ?? ""
        guard ref.isEmpty else { return false }
        switch call.name {
        case "type_text", "scroll": return true
        case "click": return call.number("x") != nil && call.number("y") != nil
        default: return false
        }
    }
}
