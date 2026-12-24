import AgentCore
import Foundation
import ProcessRunner
import ShortcutsBridge
import Testing
import TestWaits
@testable import CommonTools

/// run_script(工单 12):在用户 shell 里跑命令,只回读尾部 + 退出码;超时有上限;被打断立即结束。
struct RunScriptToolTests {
    /// 假 shell:按预设返回 / 抛错,记录收到的命令与超时。
    final class FakeScripts: ScriptRunning, @unchecked Sendable {
        private let lock = NSLock()
        private let respond: @Sendable (String) async throws -> ScriptResult
        private var callsStorage: [(command: String, timeout: Duration)] = []

        init(_ respond: @escaping @Sendable (String) async throws -> ScriptResult) {
            self.respond = respond
        }

        func run(command: String, timeout: Duration) async throws -> ScriptResult {
            lock.withLock { callsStorage.append((command, timeout)) }
            return try await respond(command)
        }

        var timeouts: [Duration] { lock.withLock { callsStorage.map(\.timeout) } }
        var commands: [String] { lock.withLock { callsStorage.map(\.command) } }
    }

    private func call(_ args: [String: String]) -> ToolCall {
        ToolCall(name: "run_script", args: args)
    }

    @Test("退出码 0:成功,回读输出与退出码;默认超时 30s")
    func success() async {
        let fake = FakeScripts { _ in ScriptResult(exitCode: 0, output: "main\n") }
        let result = await RunScriptTool(runner: fake).execute(call(["command": "git branch --show-current"]))
        #expect(result.ok)
        #expect(result.detail.contains("退出码 0") && result.detail.contains("main"))
        #expect(fake.commands == ["git branch --show-current"])
        #expect(fake.timeouts == [.seconds(30)])
    }

    @Test("说明标成必填;模型漏写时命令照常执行,不算参数错误")
    func missingDescriptionStillRuns() async throws {
        let fake = FakeScripts { _ in ScriptResult(exitCode: 0, output: "main\n") }
        let tool = RunScriptTool(runner: fake)
        #expect(try #require(tool.parameters.first { $0.name == "description" }).required)
        let result = await tool.execute(call(["command": "git branch --show-current"]))
        #expect(result.ok && fake.commands == ["git branch --show-current"])
    }

    @Test("什么都没输出时写的那一行,与界面认「无结果」的是同一个写法")
    func emptyOutputLine() async {
        let fake = FakeScripts { _ in ScriptResult(exitCode: 1, output: "") }
        let result = await RunScriptTool(runner: fake).execute(call(["command": "rg 没有这个词"]))
        #expect(result.detail == ScriptExit.line(1) + "\n" + ScriptExit.noOutput)
    }

    @Test("非零退出码:命令跑完了就算成功(退出码交给大脑判断),带退出码与输出")
    func nonZeroExit() async {
        let fake = FakeScripts { _ in ScriptResult(exitCode: 2, output: "ls: nope: No such file") }
        let result = await RunScriptTool(runner: fake).execute(call(["command": "ls nope"]))
        #expect(result.ok)
        #expect(result.detail.contains("退出码 2") && result.detail.contains("No such file"))
    }

    @Test("输出过长:只回读尾部 2000 字,并注明省略了多少")
    func tailTruncation() async {
        let long = String(repeating: "a", count: 2_500) + "TAIL"
        let fake = FakeScripts { _ in ScriptResult(exitCode: 0, output: long) }
        let result = await RunScriptTool(runner: fake).execute(call(["command": "cat big.log"]))
        #expect(result.detail.hasSuffix("TAIL"))
        #expect(result.detail.contains("前略 504 字"))
        #expect(!result.detail.contains(String(repeating: "a", count: 2_001)))
    }

    @Test("超时:失败并说明已终止;请求的超时夹到 1…120s")
    func timeoutAndClamp() async {
        let fake = FakeScripts { _ in throw ProcessRunError.timedOut }
        let result = await RunScriptTool(runner: fake).execute(call(["command": "sleep 999", "timeout_seconds": "600"]))
        #expect(!result.ok && result.detail.contains("超时"))
        _ = await RunScriptTool(runner: fake).execute(call(["command": "true", "timeout_seconds": "0"]))
        #expect(fake.timeouts == [.seconds(120), .seconds(1)])
    }

    @Test("空命令:不执行,给可读失败")
    func emptyCommand() async {
        let fake = FakeScripts { _ in ScriptResult(exitCode: 0, output: "") }
        let result = await RunScriptTool(runner: fake).execute(call(["command": "   "]))
        #expect(!result.ok)
        #expect(fake.commands.isEmpty)
    }
}

/// 工具注册表的打断(工单 12 / 20):跑子进程的工具可打断——会话取消传到工具,立即返回(子进程由 ProcessRunner 终止)。
/// 卡住的子进程由「挂到被取消为止」模拟:取消传不到工具就永远不返回,由套件时限判失败——不比墙钟。
@Suite(.timeLimit(.minutes(1)))
struct LongRunningToolInterruptTests {
    /// 卡住的执行:进来先报「已开始」,然后挂到所在任务被取消(取消时抛 CancellationError)
    final class Hang: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        private var cancelled = false
        private var startWaiters: [CheckedContinuation<Void, Never>] = []
        private var hanging: CheckedContinuation<Void, Error>?

        func hang() async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let (waiters, alreadyCancelled) = lock.withLock { () -> ([CheckedContinuation<Void, Never>], Bool) in
                        started = true
                        if !cancelled { hanging = continuation }
                        defer { startWaiters.removeAll() }
                        return (startWaiters, cancelled)
                    }
                    waiters.forEach { $0.resume() }
                    if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    cancelled = true
                    defer { hanging = nil }
                    return hanging
                }
                continuation?.resume(throwing: CancellationError())
            }
        }

        /// 等到执行已经开始挂着(已开始则立即返回);实现退化、一直没开始时到点记一条失败(记在调用处),不再挂住
        func waitUntilStarted(sourceLocation: SourceLocation = #_sourceLocation) async {
            _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.waitUntilStartedUnbounded() }
        }

        private func waitUntilStartedUnbounded() async {
            await withCheckedContinuation { continuation in
                let now = lock.withLock { () -> Bool in
                    if started { return true }
                    startWaiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }
    }

    /// 卡住的快捷指令(响应取消)
    final class HangingShortcuts: ShortcutsRunning, @unchecked Sendable {
        let hang: Hang
        init(_ hang: Hang) { self.hang = hang }
        func listNames() async throws -> [String] { [] }
        func run(name: String, input: String?) async throws -> String {
            try await hang.hang()
            return ""
        }
    }

    @Test("run_script / run_shortcut:执行中取消会话 → 立即结束", arguments: [
        ToolCall(name: "run_script", args: ["command": "sleep 30"]),
        ToolCall(name: "run_shortcut", args: ["name": "卡住"]),
    ])
    func cancellationReachesTool(_ call: ToolCall) async throws {
        let hang = Hang()
        let scripts = RunScriptToolTests.FakeScripts { _ in
            try await hang.hang()
            return ScriptResult(exitCode: 0, output: "")
        }
        let registry = ToolRegistry(tools: [RunScriptTool(runner: scripts), RunShortcutTool(runner: HangingShortcuts(hang))])
        let running = Task { try await registry.execute(call) }
        await hang.waitUntilStarted() // 已经卡在执行里,再取消
        let start = ContinuousClock.now
        running.cancel()
        let result = try await TestWaits.result(running)
        if ProcessInfo.processInfo.environment["VELA_PERF_TESTS"] == "1" {
            #expect(ContinuousClock.now - start < .seconds(1))
        }
        #expect(!result.ok)
    }
}

/// 真 shell(用户的登录 shell):工作目录是主目录,输出与退出码读回。
struct ShellScriptRunnerTests {
    @Test("真 shell 跑一条命令:在主目录下执行,输出与退出码读回")
    func runsInHomeDirectory() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let result = try await ShellScriptRunner().run(command: "echo vela-ok; pwd; exit 4", timeout: .seconds(10))
        #expect(result.exitCode == 4)
        #expect(result.output.hasSuffix("vela-ok\n\(home)\n"))
    }
}
