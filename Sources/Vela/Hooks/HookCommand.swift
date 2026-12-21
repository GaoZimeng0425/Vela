import AgentCore
import CommonTools
import Foundation
import ProcessRunner

/// 跑命令那种钩子(ADR-0028 第 15 节):命令跑在用户的登录 shell 里(`ScriptRunning`,同 run_script),
/// 事件载荷的 JSON 写在它的标准输入上;标准输出是与 MCP 钩子同一个事件上同形状的回执 JSON,由 `HookWire` 翻译,
/// 什么都没输出 = 没有意见。不过放行卡:规则是用户自己写在 `hooks.json` 里的,钩子做不了动作,只能给结论、改写、加话。
/// 非零退出、超时、起不来都在这里接住,走 `HookMounting.failed` 那条路(MCP 钩子失败的同一条),循环照常往下走
enum HookCommand {
    /// 命令规则的调用器。`command` 是规则里写的那条命令,`runner` 是命令的执行器(测试注入假的)
    static func caller(rule: HookRule, command: String, runner: any ScriptRunning,
                       announce: @escaping @Sendable (String) -> Void) -> LoopExternalCaller {
        LoopExternalCaller(
            call: { [announce] input in
                // 载荷经临时文件进标准输入:`exec < 文件` 把当前 shell 的 stdin 换成它,换行后的命令不论什么结构都读得到。
                // 走文件不走命令串:载荷可能有几十上百 KB,塞进 argv 会撞上参数长度的上限。
                // 原子写,创建时就是 0600:载荷里有会话内容,别的用户读不得
                let file = FileManager.default.temporaryDirectory
                    .appendingPathComponent("vela-hook-\(UUID().uuidString)")
                do {
                    try RegularFile.write(Data(input.encoded().utf8), to: file)
                } catch {
                    return Self.failed(rule, input: input, reason: "载荷写不成临时文件:\(error)", announce: announce)
                }
                defer { try? FileManager.default.removeItem(at: file) }
                let result: ScriptResult
                do {
                    result = try await runner.run(command: "exec < '\(file.path)'\n\(command)", timeout: rule.timeout)
                } catch let cancelled as CancellationError {
                    throw cancelled
                } catch ProcessRunError.timedOut {
                    return Self.failed(rule, input: input, reason: "等了 \(Self.spoken(rule.timeout)) 没结束,已终止", announce: announce)
                } catch ProcessRunError.launchFailed(let reason) {
                    return Self.failed(rule, input: input, reason: "启动 shell 失败:\(reason)", announce: announce)
                } catch {
                    return Self.failed(rule, input: input, reason: "\(error)", announce: announce)
                }
                guard result.exitCode == 0 else {
                    return Self.failed(rule, input: input, reason: Self.exitReason(result), announce: announce)
                }
                // 什么都没输出 = 没有意见,不报;有输出交给 HookWire 按 MCP 钩子的形状认
                let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            },
            report: { [announce] problem in
                announce("钩子 \(rule.hookName)(\(rule.event)):\(problem)")
            })
    }

    /// 一次失败:报一条;规则写了「失败时拦下」且这个点拦得了,交回拦下的回包,否则没有结论(HookMounting 同一条)
    private static func failed(_ rule: HookRule, input: JSONValue, reason: String,
                               announce: @escaping @Sendable (String) -> Void) -> String? {
        HookMounting.failed(rule, input: input, reason: reason, announce: announce)
    }

    /// 非零退出的原因:退出码带上输出尾部(报错多半写在里面),并成一行,太长截断
    private static func exitReason(_ result: ScriptResult) -> String {
        let output = result.output.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let tail = output.count > 200 ? "…\(output.suffix(200))" : output
        return tail.isEmpty ? "退出码 \(result.exitCode)" : "退出码 \(result.exitCode):\(tail)"
    }

    /// 给人看的时长(与 MCPServer 里给 MCP 钩子报错用的 Duration.spoken 同口径):满一秒说几秒,不满说「不到 1 秒」
    private static func spoken(_ timeout: Duration) -> String {
        let seconds = Int(timeout.components.seconds)
        return seconds >= 1 ? "\(seconds) 秒" : "不到 1 秒"
    }
}
