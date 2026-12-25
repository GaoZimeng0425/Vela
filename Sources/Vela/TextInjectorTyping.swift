import AgentCore
import CommonTools
import ComputerUse
import Foundation

/// type_text 的生产实现:走 TextInjector 三级回落(AX 直写 → ⌘V → 逐字符)。
/// 每次打字前重新捕获焦点(agent 决策期间焦点可能已变)。
struct TextInjectorTyping: TextTyping {
    let injector: any TextInjecting
    /// 目标应用不在前台时走这条(不经 TextInjector:它认前台焦点,听写也共用它)
    var background = BackgroundTextWriter()

    func type(_ text: String, inBackground pid: pid_t, noteExisting: Bool) async -> ToolResult {
        await background.type(text, pid: pid, noteExisting: noteExisting)
    }

    func type(_ text: String) async -> ToolResult {
        injector.captureTarget()
        let outcome = await injector.inject(text)
        switch outcome {
        case .injectedAX, .injectedAXUnverified, .injectedPaste, .injectedKeystroke:
            return ToolResult(effect: outcome.actionEffect, detail: "已输入 \(text.count) 字")
        case .skippedSecureField:
            return ToolResult(effect: .rejected, detail: "目标看起来是密码框,拒绝输入")
        case .failed(let reason):
            // 通道全败可能已部分上屏 → uncertain;照旧报失败(既有行为,A-1 不改)
            return ToolResult(ok: false, detail: "打字失败:\(reason)", effect: outcome.actionEffect)
        }
    }
}
