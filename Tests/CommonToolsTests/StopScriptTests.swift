import AgentCore
import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import CommonTools

/// stop_script(2026-12-23):按任务号停掉这次运行里放后台的某一条,别的照跑;停没停成、怎么收的场都照实说。
@Suite("停掉一条后台命令", .timeLimit(.minutes(5)))
struct StopScriptTests {
    /// 假 shell:`hang` 里的命令挂到所在任务被取消;`deaf` 里的被取消时恰好跑完(不抛取消,照常交回结果)
    struct Stage: ScriptRunning {
        var hang: Set<String> = []
        var deaf: Set<String> = []

        func run(command: String, timeout: Duration) async throws -> ScriptResult {
            if hang.contains(command) { try await Task.sleep(for: .seconds(3600)) }
            if deaf.contains(command) { try? await Task.sleep(for: .seconds(3600)) }
            return ScriptResult(exitCode: 5, output: "\(command) 完成\n")
        }
    }

    /// 另一个任务走到了哪里的记号
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var up = false
        func raise() { lock.withLock { up = true } }
        var isUp: Bool { lock.withLock { up } }
    }

    /// 停一条按预设回的假登记处(只为把时长写成定值)
    struct Preset: BackgroundScripting {
        let reply: BackgroundScriptStop
        func start(_ command: String, writeFolders: [String]) async -> String { "job-1" }
        func wait(_ job: String, for timeout: Duration) async -> BackgroundScriptOutcome { .unknown }
        func stop(_ job: String) async -> BackgroundScriptStop { reply }
        func terminateAll() async {}
    }

    private func stop(_ args: [String: String], in scripts: any BackgroundScripting) async -> ToolResult {
        await BackgroundScripts.$current.withValue(scripts) {
            await StopScriptTool().execute(ToolCall(name: "stop_script", args: args))
        }
    }

    private func wait(_ job: String, in scripts: any BackgroundScripting) async -> ToolResult {
        await BackgroundScripts.$current.withValue(scripts) {
            await WaitScriptTool().execute(ToolCall(name: "wait_script", args: ["job": job, "timeout_seconds": "60"]))
        }
    }

    // MARK: - 真 shell

    @Test("真 shell:两条后台命令停第一条——它和它起的子进程都没了,第二条照跑到完")
    func realShellStopsOneProcessGroup() async throws {
        let folder = TestTempRoot.url.appendingPathComponent("stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pids = folder.appendingPathComponent("pids")
        let go = folder.appendingPathComponent("go")
        let sandbox = ScriptSandbox(home: folder, temporary: [ScriptSandbox.canonicalPath(of: folder.path)])
        let jobs = ScriptJobs(runner: ShellScriptRunner(shell: "/bin/zsh", home: folder, sandbox: sandbox))
        // 第一条:shell 自己 + 它起的子进程,两个进程号写完再改名,读到的一定是全的;两边都自己有上限(600 秒)
        let first = await jobs.start("sleep 600 & echo $$ $! > pids.part; mv pids.part pids; wait")
        // 第二条:等到测试放行才往下走,放行在第一条停掉之后
        let second = await jobs.start("for i in {1..6000}; do [ -e go ] && break; sleep 0.1; done; [ -e go ] && echo 第二条跑到完; exit 4")
        #expect(await TestWaits.until { FileManager.default.fileExists(atPath: pids.path) })
        let group = try String(contentsOf: pids, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        try #require(group.count == 2)
        #expect(group.allSatisfy { kill($0, 0) == 0 })

        let stopped = await stop(["job": first], in: jobs)
        #expect(stopped.ok && stopped.detail.contains(first))
        #expect(await TestWaits.until { group.allSatisfy { kill($0, 0) == -1 && errno == ESRCH } })

        try Data().write(to: go)
        let rest = await wait(second, in: jobs)
        #expect(rest.ok && rest.detail.contains("退出码 4") && rest.detail.contains("第二条跑到完"))
    }

    // MARK: - 停成了

    @Test("停成了:写明停的是哪条、跑了多久、做到哪一步说不准", arguments: [
        (Duration.milliseconds(300), "不到 1 秒"), (.seconds(42), "42 秒"), (.seconds(185), "3 分 5 秒"), (.seconds(7_500), "2 小时 5 分"),
    ])
    func stoppedReply(after: Duration, spelled: String) async {
        let result = await stop(["job": " job-2 "], in: Preset(reply: .stopped(after: after)))
        #expect(result.ok && result.effect == .confirmed)
        #expect(result.detail.contains("已停掉 job-2") && result.detail.contains("跑了 \(spelled)") && result.detail.contains("做到哪一步说不准"))
    }

    @Test("停掉以后再取它的结果:说是 stop_script 停掉的;运行结束时才被终止的是另一种说法")
    func waitAfterStop() async {
        let jobs = ScriptJobs(runner: Stage(hang: ["du", "find"]))
        let stopped = await jobs.start("du")
        let ended = await jobs.start("find")
        _ = await stop(["job": stopped], in: jobs)
        await jobs.terminateAll()
        let mine = await wait(stopped, in: jobs)
        #expect(!mine.ok && mine.effect == .uncertain)
        #expect(mine.detail.contains("stop_script") && mine.detail.contains("停掉") && !mine.detail.contains("任务结束"))
        let run = await wait(ended, in: jobs)
        #expect(!run.ok && run.detail.contains("任务结束") && !run.detail.contains("stop_script"))
    }

    @Test("正等着它时把它停掉:等的那一方立刻回来,也说是停掉的")
    func stopWhileWaiting() async {
        let jobs = ScriptJobs(runner: Stage(hang: ["du"]))
        let job = await jobs.start("du")
        let entered = Flag()
        let waiting = Task {
            entered.raise()
            return await jobs.wait(job, for: .seconds(60))
        }
        #expect(await TestWaits.until { entered.isUp })
        guard case .stopped(let after) = await jobs.stop(job) else {
            Issue.record("还在跑的应当停成")
            return
        }
        #expect(await TestWaits.value(waiting) == .stopped(after: after))
    }

    @Test("重复停同一条:不出错,第二次说已经停过,时长还是第一次停的时候")
    func stopTwice() async {
        let jobs = ScriptJobs(runner: Stage(hang: ["du"]))
        let job = await jobs.start("du")
        guard case .stopped(let after) = await jobs.stop(job) else {
            Issue.record("还在跑的应当停成")
            return
        }
        #expect(await jobs.stop(job) == .alreadyStopped(after: after))
        let again = await stop(["job": job], in: jobs)
        #expect(again.ok && again.detail.contains(job) && again.detail.contains("早先已经停掉"))
    }

    // MARK: - 没有可停的

    @Test("已经跑完的:给它的退出码与输出末尾,不说停掉了;停过一次之后再取,结果还在")
    func alreadyFinished() async {
        let jobs = ScriptJobs(runner: Stage())
        let job = await jobs.start("ls")
        let before = await wait(job, in: jobs)
        for _ in 0..<2 {
            let result = await stop(["job": job], in: jobs)
            #expect(result.ok && result.detail.contains("已经跑完") && result.detail.hasSuffix("退出码 5\nls 完成\n"))
            #expect(!result.detail.contains("停掉"))
        }
        #expect(await wait(job, in: jobs) == before)
    }

    @Test("停的同时恰好跑完:以实际结果为准")
    func finishesWhileStopping() async {
        let jobs = ScriptJobs(runner: Stage(deaf: ["make"]))
        let job = await jobs.start("make")
        #expect(await jobs.stop(job) == .finished(exitCode: 5, output: "make 完成\n"))
        #expect(await jobs.wait(job, for: .seconds(60)) == .finished(exitCode: 5, output: "make 完成\n"))
    }

    @Test("运行结束时已经被终止的:不算 stop_script 停的")
    func afterRunEnded() async {
        let jobs = ScriptJobs(runner: Stage(hang: ["du"]))
        let job = await jobs.start("du")
        await jobs.terminateAll()
        let result = await stop(["job": job], in: jobs)
        #expect(!result.ok && result.effect == .uncertain && result.detail.contains("任务结束"))
    }

    @Test("任务号写错、缺任务号、这次运行没有登记处:各有可读的失败")
    func unusableCalls() async {
        let jobs = ScriptJobs(runner: Stage())
        let unknown = await stop(["job": "job-7"], in: jobs)
        #expect(!unknown.ok && unknown.effect == .rejected && unknown.detail.contains("没有 job-7"))
        for args in [[:], ["job": "  "]] {
            let missing = await stop(args, in: jobs)
            #expect(!missing.ok && missing.detail.contains("stop_script 缺少任务号"))
        }
        let noScope = await StopScriptTool().execute(ToolCall(name: "stop_script", args: ["job": "job-1"]))
        #expect(!noScope.ok && noScope.effect == .rejected && noScope.detail.contains("没有放后台的命令"))
    }

    // MARK: - 模型怎么知道有它

    @Test("工具目录里有它:只要任务号,不用先看屏幕,不和别的调用同时跑;放后台成功的话里提到它")
    func discoverable() async throws {
        let spec = try #require(ToolRegistry().specs.first { $0.name == "stop_script" })
        #expect(spec.parameters.map(\.name) == ["job"] && spec.parameters.allSatisfy(\.required))
        #expect(!spec.needsFreshObservation && !spec.runsConcurrently)
        let call = ToolCall(name: "run_script", args: ["command": "ls", "background": "true"])
        let started = await BackgroundScripts.$current.withValue(ScriptJobs(runner: Stage())) {
            await RunScriptTool(runner: Stage()).execute(call)
        }
        #expect(started.ok && started.detail.contains("stop_script"))
    }
}
