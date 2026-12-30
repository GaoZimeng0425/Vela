import AgentCore
import Foundation
import ProcessRunner
import Testing
import TestWaits
@testable import CommonTools

/// 后台命令(2026-12-21):run_script 的 background 放后台、wait_script 取结果;按运行隔离;运行结束全部终止。
@Suite(.timeLimit(.minutes(5)))
struct BackgroundScriptTests {
    /// 假 shell:记下命令与超时,按预设回;`hang` 里的命令一直挂到所在任务被取消(取消时抛 CancellationError)
    final class Stage: ScriptRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(command: String, timeout: Duration)] = []
        private let hang: Set<String>

        init(hang: Set<String> = []) { self.hang = hang }

        func run(command: String, timeout: Duration) async throws -> ScriptResult {
            lock.withLock { calls.append((command, timeout)) }
            if hang.contains(command) { try await Task.sleep(for: .seconds(3600)) }
            return ScriptResult(exitCode: 0, output: "\(command) 完成\n")
        }

        var commands: [String] { lock.withLock { calls.map(\.command) } }
        var timeouts: [Duration] { lock.withLock { calls.map(\.timeout) } }
    }

    /// 记下被怎么调的假登记处,按预设回
    final class Ledger: BackgroundScripting, @unchecked Sendable {
        private let lock = NSLock()
        private var asks: [(job: String, timeout: Duration)] = []
        private let reply: BackgroundScriptOutcome

        init(_ reply: BackgroundScriptOutcome) { self.reply = reply }

        func start(_ command: String, writeFolders: [String]) async -> String { "job-\(command)" }
        func wait(_ job: String, for timeout: Duration) async -> BackgroundScriptOutcome {
            lock.withLock { asks.append((job, timeout)) }
            return reply
        }

        func stop(_ job: String) async -> BackgroundScriptStop { .unknown }
        func terminateAll() async {}

        var asked: [(job: String, timeout: Duration)] { lock.withLock { asks } }
    }

    private func backgroundCall(_ command: String) -> ToolCall {
        ToolCall(id: "", name: "run_script", arguments: .object(["command": .string(command), "background": .bool(true)]))
    }

    private func waitCall(_ args: [String: String]) -> ToolCall { ToolCall(name: "wait_script", args: args) }

    // MARK: - 登记处

    @Test("放后台:立刻拿到任务号,取结果时才等它;任务号递增;不认识的任务号回 unknown;不设超时")
    func startAndWait() async {
        let stage = Stage()
        let jobs = ScriptJobs(runner: stage)
        let first = await jobs.start("du -sh ~")
        let second = await jobs.start("ls")
        #expect(first == "job-1" && second == "job-2")
        let one = await jobs.wait("job-1", for: .seconds(60))
        let two = await jobs.wait("job-2", for: .seconds(60))
        #expect(one == .finished(exitCode: 0, output: "du -sh ~ 完成\n"))
        #expect(two == .finished(exitCode: 0, output: "ls 完成\n"))
        #expect(await jobs.wait("job-9", for: .seconds(60)) == .unknown)
        #expect(stage.timeouts == [ScriptJobs.lifetime, ScriptJobs.lifetime])
    }

    @Test("等到上限还没完:回 stillRunning,命令照跑;terminateAll 之后它以「已被终止」收场")
    func timeoutThenTerminate() async {
        let jobs = ScriptJobs(runner: Stage(hang: ["du"]))
        let job = await jobs.start("du")
        let running = await jobs.wait(job, for: .milliseconds(100))
        guard case .stillRunning = running else {
            Issue.record("还在跑的命令应回 stillRunning,实际:\(running)")
            return
        }
        await jobs.terminateAll()
        let ended = await jobs.wait(job, for: .seconds(60))
        guard case .failed(let reason) = ended else {
            Issue.record("终止后应回 failed,实际:\(ended)")
            return
        }
        #expect(reason.contains("已被终止"))
    }

    @Test("terminateAll:只动还在跑的,已结束的结果原样留着;重复调没有副作用")
    func terminateAllKeepsFinished() async {
        let jobs = ScriptJobs(runner: Stage(hang: ["long"]))
        let quick = await jobs.start("quick")
        let done = await jobs.wait(quick, for: .seconds(60))
        let long = await jobs.start("long")
        await jobs.terminateAll()
        await jobs.terminateAll()
        #expect(await jobs.wait(quick, for: .seconds(60)) == done)
        let ended = await jobs.wait(long, for: .seconds(60))
        guard case .failed = ended else {
            Issue.record("还在跑的应被终止,实际:\(ended)")
            return
        }
    }

    @Test("shell 起不来:第一次取结果时才看得到,写明原因")
    func launchFailure() async {
        final class NoShell: ScriptRunning, @unchecked Sendable {
            func run(command: String, timeout: Duration) async throws -> ScriptResult {
                throw ProcessRunError.launchFailed("/bin/zsh: 没有这个文件")
            }
        }
        let jobs = ScriptJobs(runner: NoShell())
        let job = await jobs.start("ls")
        let outcome = await jobs.wait(job, for: .seconds(60))
        #expect(outcome == .failed("启动 shell 失败:/bin/zsh: 没有这个文件"))
    }

    @Test("真 shell:放后台的命令跑到完,输出与退出码读回")
    func realShell() async {
        let jobs = ScriptJobs(runner: ShellScriptRunner())
        let job = await jobs.start("echo vela-bg; exit 7")
        let outcome = await jobs.wait(job, for: .seconds(60))
        guard case .finished(let exitCode, let output) = outcome else {
            Issue.record("应跑完,实际:\(outcome)")
            return
        }
        #expect(exitCode == 7 && output.hasSuffix("vela-bg\n"))
    }

    // MARK: - run_script

    @Test("run_script 放后台:这次运行没有登记处 → 可读的失败,并说明两条出路")
    func backgroundWithoutScope() async {
        let result = await RunScriptTool(runner: Stage()).execute(backgroundCall("du -sh ~"))
        #expect(!result.ok && result.effect == .rejected)
        #expect(result.detail.contains("放不了后台") && result.detail.contains("120 秒"))
    }

    @Test("run_script 放后台:立刻返回任务号与取结果的办法,不在这里等命令;字符串写的 true 也认")
    func backgroundReturnsAtOnce() async {
        let stage = Stage(hang: ["du"])
        let call = ToolCall(name: "run_script", args: ["command": "du", "background": "true"])
        let result = await BackgroundScripts.$current.withValue(ScriptJobs(runner: stage)) {
            await RunScriptTool(runner: stage).execute(call)
        }
        #expect(result.ok && result.detail.contains("job-1") && result.detail.contains("wait_script"))
        // 命令在它自己的任务里起跑,比返回晚一步:等到它真跑了再数
        await TestWaits.until { stage.commands.count == 1 }
        #expect(stage.commands == ["du"])
    }

    @Test("没写 background、或写 false:照旧前台跑")
    func foregroundUnchanged() async {
        let stage = Stage(hang: ["du"])
        let plain = await RunScriptTool(runner: stage).execute(ToolCall(name: "run_script", args: ["command": "echo hi"]))
        let no = await RunScriptTool(runner: stage).execute(ToolCall(name: "run_script", args: ["command": "echo hi", "background": "false"]))
        #expect(plain.ok && plain.detail.contains("echo hi 完成"))
        #expect(no.ok && no.detail.contains("echo hi 完成"))
    }

    // MARK: - wait_script

    @Test("wait_script:跑完了给退出码与输出末尾;超时夹到 1…600 秒,默认 600;任务号去首尾空白")
    func waitFinished() async {
        let long = String(repeating: "b", count: 2_500) + "END"
        let ledger = Ledger(.finished(exitCode: 3, output: long))
        let tool = WaitScriptTool()
        let result = await BackgroundScripts.$current.withValue(ledger) { await tool.execute(waitCall(["job": " job-2 "])) }
        #expect(result.ok && result.detail.contains("退出码 3") && result.detail.hasSuffix("END"))
        _ = await BackgroundScripts.$current.withValue(ledger) {
            await tool.execute(waitCall(["job": "job-2", "timeout_seconds": "9999"]))
        }
        _ = await BackgroundScripts.$current.withValue(ledger) {
            await tool.execute(waitCall(["job": "job-2", "timeout_seconds": "0"]))
        }
        #expect(ledger.asked.map(\.job) == ["job-2", "job-2", "job-2"])
        #expect(ledger.asked.map(\.timeout) == [.seconds(600), .seconds(600), .seconds(1)])
    }

    @Test("wait_script:还没跑完 → 成功、写明可以再等;没跑完就断 → 失败、效果不确定;没有的任务号 / 缺任务号 / 没登记处 → 可读的失败")
    func waitOutcomes() async {
        let tool = WaitScriptTool()
        let running = await BackgroundScripts.$current.withValue(Ledger(.stillRunning(elapsed: .seconds(120)))) {
            await tool.execute(waitCall(["job": "job-1"]))
        }
        #expect(running.ok && running.detail.contains("还没跑完"))
        let broken = await BackgroundScripts.$current.withValue(Ledger(.failed("已被终止"))) {
            await tool.execute(waitCall(["job": "job-1"]))
        }
        #expect(!broken.ok && broken.effect == .uncertain)
        let unknown = await BackgroundScripts.$current.withValue(Ledger(.unknown)) { await tool.execute(waitCall(["job": "job-7"])) }
        #expect(!unknown.ok && unknown.detail.contains("job-7"))
        let missing = await BackgroundScripts.$current.withValue(Ledger(.unknown)) { await tool.execute(waitCall([:])) }
        #expect(!missing.ok && missing.detail.contains("缺少任务号"))
        let noScope = await tool.execute(waitCall(["job": "job-1"]))
        #expect(!noScope.ok)
    }

    @Test("工具目录里有 wait_script;它只等不执行:不用先看屏幕,能和别的调用同时跑,可打断")
    func catalogEntry() {
        let spec = WaitScriptTool().spec
        #expect(spec.name == "wait_script" && spec.parameters.map(\.name) == ["job", "timeout_seconds"])
        #expect(!spec.needsFreshObservation && spec.runsConcurrently && WaitScriptTool().interruptible)
        #expect(RunScriptTool().parameters.map(\.name) == ["description", "command", "timeout_seconds", "background", "write_folders"])
    }
}
