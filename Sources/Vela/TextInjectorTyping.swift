import Foundation
import AgentCore
import TextInjector
import Tools

/// type_text 的生产实现:走 TextInjector 三级回落(AX 直写 → ⌘V → 逐字符)。
/// 每次打字前重新捕获焦点(agent 决策期间焦点可能已变)。
struct TextInjectorTyping: TextTyping {
    let injector: any TextInjecting

    func type(_ text: String) async -> ToolResult {
        injector.captureTarget()
        let outcome = await injector.inject(text)
        switch outcome {
        case .injectedAX, .injectedPaste, .injectedKeystroke:
            return .success("已输入 \(text.count) 字")
        case .skippedSecureField:
            return .failure("目标看起来是密码框,拒绝输入")
        case .failed(let reason):
            return .failure("打字失败:\(reason)")
        }
    }
}
