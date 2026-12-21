import AgentCore
import CommonTools
import Foundation

/// 跑命令那种钩子(ADR-0028 第 15 节):命令跑在用户的登录 shell 里(`ScriptRunning`,同 run_script),
/// 事件载荷的 JSON 写在它的标准输入上;标准输出是与 MCP 钩子同一个事件上同形状的回执 JSON,由 `HookWire` 翻译,
/// 什么都没输出 = 没有意见。不过放行卡:规则是用户自己写在 `hooks.json` 里的,钩子做不了动作,只能给结论、改写、加话。
/// 非零退出、超时、起不来都在这里接住,走 `HookMounting.failed` 那条路(MCP 钩子失败的同一条),循环照常往下走
enum HookCommand {
    /// 命令规则的调用器。`command` 是规则里写的那条命令,`runner` 是命令的执行器(测试注入假的)
    static func caller(rule: HookRule, command: String, runner: any ScriptRunning,
                       announce: @escaping @Sendable (String) -> Void) -> LoopExternalCaller {
        LoopExternalCaller(call: { _ in nil }, report: { [announce] problem in
            announce("钩子 \(rule.hookName)(\(rule.event)):\(problem)")
        })
    }
}
