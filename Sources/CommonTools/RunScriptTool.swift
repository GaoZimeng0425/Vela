import Foundation
import AgentCore
import ProcessRunner

/// 在用户 shell 里跑一条命令的结果:退出码 + 合并后的输出(stdout / stderr 按写入顺序)。
public struct ScriptResult: Sendable, Equatable {
    public let exitCode: Int32
    public let output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

/// 跑 shell 命令的能力(工单 12;照 ShortcutsRunning 的模式)。
/// 超时 → 抛 `ProcessRunError.timedOut`(子进程已终止);会话取消 → 抛 `CancellationError`(同样终止)。
public protocol ScriptRunning: Sendable {
    func run(command: String, timeout: Duration) async throws -> ScriptResult
}

/// 真实现:用户的登录 shell(`$SHELL -l -c`,拿到 Homebrew 等 PATH),工作目录 = 主目录。
public struct ShellScriptRunner: ScriptRunning {
    /// 拿不到 `$SHELL` 时用的 shell(macOS 默认)
    public static let fallbackShell = "/bin/zsh"

    private let shell: String
    private let home: URL

    public init(
        shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? ShellScriptRunner.fallbackShell,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.shell = shell
        self.home = home
    }

    public func run(command: String, timeout: Duration) async throws -> ScriptResult {
        let process = try SystemProcess(
            executable: shell, arguments: ["-l", "-c", command], currentDirectory: home, mergeOutput: true)
        let output = try await process.output(within: timeout)
        return ScriptResult(exitCode: output.exitCode, output: output.stdout)
    }
}

/// run_script:在用户 shell 里执行命令,回读输出尾部 + 退出码。每条命令执行前要用户放行
/// (门控规则 5,放行记忆按命令);可打断:会话取消即终止子进程。
/// 命令跑完就算成功,不论退出码(grep 没匹配退出 1 也是有效结论,由大脑读退出码判断);
/// 失败只指没跑完:超时、shell 起不来、被打断。
public struct RunScriptTool: AgentTool {
    public let name = "run_script"
    public let description = "在用户的 shell 里执行一条命令(工作目录为主目录),回读输出末尾与退出码;每条命令执行前用户要放行。适合查文件、跑 git / 构建 / 脚本。"
    public let parameters = [
        ToolParam(type: "string", name: "command", description: "完整的 shell 命令,如 git -C ~/code/vela status"),
        ToolParam(type: "number", name: "timeout_seconds", description: "超时秒数,默认 30,最多 120", required: false),
    ]
    public let interruptible = true

    static let defaultTimeoutSeconds = 30.0
    static let timeoutRange = 1.0...120.0
    /// 回读输出的上限(字符,取尾部)
    static let outputTailLimit = 2_000

    private let runner: any ScriptRunning
    /// AppleScript / JXA 会对前台应用动手(按键、取选区):前台是 Vela(对话窗口)时先切到目标应用;
    /// 普通 shell 命令不碰界面,不切
    private let foreground: ForegroundGuard

    public init(runner: any ScriptRunning = ShellScriptRunner(), foreground: ForegroundGuard = .inactive) {
        self.runner = runner
        self.foreground = foreground
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let command = ScriptCommand.text(of: call) else {
            return .failure("run_script 缺少命令")
        }
        let requested = call.number("timeout_seconds") ?? Self.defaultTimeoutSeconds
        let seconds = min(max(requested, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound)
        if Self.drivesUI(command), let refusal = await foreground.prepare() { return refusal }
        do {
            let result = try await runner.run(command: command, timeout: .seconds(seconds))
            // 退出码 + 输出即证据 → confirmed
            return ToolResult(effect: .confirmed, detail: "退出码 \(result.exitCode)\n\(Self.tail(of: result.output))")
        } catch ProcessRunError.timedOut {
            // 命令跑了一段才被杀:可能已做事 → uncertain(照旧报失败)
            return ToolResult(ok: false, detail: "超时:\(Int(seconds))s 内没结束,已终止", effect: .uncertain)
        } catch ProcessRunError.launchFailed(let reason) {
            return ToolResult(effect: .rejected, detail: "启动 shell 失败:\(reason)")
        } catch is CancellationError {
            // 打断前命令在跑:效果未知 → uncertain(照旧报失败)
            return ToolResult(ok: false, detail: "已被打断,命令已终止", effect: .uncertain)
        } catch {
            return ToolResult(effect: .rejected, detail: "执行失败:\(error.localizedDescription)")
        }
    }

    /// 会不会对前台界面动手:命令里以独立命令词出现 osascript(AppleScript / JXA)、automator(工作流),
    /// 或 `shortcuts run`(快捷指令,与 run_shortcut 同理)——含路径前缀、管道或分号之后;
    /// 或直接跑 .scpt / .scptd / .applescript 脚本文件。只认这些,普通命令不切前台。
    /// 不认(已知漏网,模型要动界面应该用 run_shortcut / 按键等工具):`open x.workflow`、`open shortcuts://…`
    /// 这类经 open 转手的——open 本身太常见,按它切前台会误伤普通命令
    static func drivesUI(_ command: String) -> Bool {
        let patterns = [
            #"(^|[\s;&|(`$/"'])(osascript|automator)([\s;&|)"'`]|$)"#,
            #"(^|[\s;&|(`$/"'])shortcuts\s+run([\s;&|)"'`]|$)"#,
            #"\.(scpt|scptd|applescript)([\s;&|)"'`]|$)"#,
        ]
        return patterns.contains { command.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// 只回读尾部(报错和结论通常在最后),注明前面省略了多少。
    static func tail(of output: String) -> String {
        guard !output.isEmpty else { return "(无输出)" }
        guard output.count > outputTailLimit else { return output }
        return "…(前略 \(output.count - outputTailLimit) 字)\n" + output.suffix(outputTailLimit)
    }
}
