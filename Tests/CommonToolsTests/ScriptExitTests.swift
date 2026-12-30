import AgentCore
import Foundation
import ProcessRunner
import Testing
import TestTempRoot
import TestWaits
@testable import CommonTools

/// 应用退出时的收尾(ADR-0039):还在跑的 run_script 命令(前台与放后台的)连同子进程一起终止;
/// 正常返回了的命令留下的 `nohup` 服务不碰。真 shell,每条命令自己有上限(40 秒)
@Suite("退出时收掉还在跑的命令", .timeLimit(.minutes(1)))
struct ScriptExitTests {
    /// 一处装配:自己的临时主目录;名册是这条测试自己的,不碰全进程共用的那一份
    private struct Stage {
        let home: URL
        let roster = ProcessRoster()

        init() throws {
            home = TestTempRoot.url.appendingPathComponent("exit-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        }

        /// 每次新建一个:真机上前台、后台各用各的 runner,名册是同一份
        var runner: ShellScriptRunner {
            ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(
                environment: [:], home: home, temporary: [ScriptSandbox.canonicalPath(of: home.path)]), roster: roster)
        }

        /// 命令写下的进程号:先写旁边再改名,读到的一定是全的
        func pids(_ name: String) async throws -> [pid_t] {
            let file = home.appendingPathComponent(name)
            #expect(await TestWaits.until(within: .seconds(20)) { FileManager.default.fileExists(atPath: file.path) })
            return try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        }

        /// 收尾会堵住线程,放到后台线程上跑;`limit` 内没返回就红
        func exit(grace: Duration, within limit: Duration = .seconds(20), sourceLocation: SourceLocation = #_sourceLocation) async {
            _ = await TestWaits.bounded(within: limit, sourceLocation: sourceLocation) {
                await withCheckedContinuation { continuation in
                    Thread.detachNewThread {
                        roster.terminateAll(grace: grace)
                        continuation.resume()
                    }
                }
            }
        }
    }

    /// 还在跑(僵尸不算)
    private static func runs(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0
    }

    private func call(_ command: String) -> ToolCall {
        ToolCall(name: "run_script", args: ["command": command, "timeout_seconds": "60"])
    }

    @Test("一条前台、一条后台都在跑:收尾返回时两条和它们起的子进程都没了;结果说是被终止的,不说跑完了")
    func collectsForegroundAndBackground() async throws {
        let stage = try Stage()
        let jobs = ScriptJobs(runner: stage.runner)
        let foreground = Task { await RunScriptTool(runner: stage.runner).execute(call("sleep 40 & echo $$ $! > a.part; mv a.part a; wait")) }
        let background = await jobs.start("sleep 40 & echo $$ $! > b.part; mv b.part b; wait")
        let pids = try await stage.pids("a") + stage.pids("b")
        try #require(pids.count == 4)
        #expect(pids.allSatisfy(Self.runs))

        await stage.exit(grace: .seconds(10))
        #expect(!pids.contains(where: Self.runs))

        let result = try #require(await TestWaits.value(foreground))
        #expect(!result.ok && result.effect == .uncertain && result.detail.contains("已终止"))
        guard case .failed(let reason) = await jobs.wait(background, for: .seconds(10)) else {
            Issue.record("后台那条应当说是被终止的")
            return
        }
        #expect(reason.contains("已被终止"))
    }

    @Test("不理 TERM 的命令和它的子进程:宽限期一过强杀,收尾返回时已经没了")
    func killsThoseIgnoringTerm() async throws {
        let stage = try Stage()
        let jobs = ScriptJobs(runner: stage.runner)
        // 套一层 sh:zsh 的 trap '' 不传给它放后台的子进程,TERM 一到子进程就没了,shell 跟着退(本机实测),测不到强杀
        _ = await jobs.start("/bin/sh -c 'trap \"\" TERM; sleep 40 & echo $$ $! > a.part; mv a.part a; wait'")
        let pids = try await stage.pids("a")
        try #require(pids.count == 2)
        #expect(pids.allSatisfy(Self.runs))
        await stage.exit(grace: .milliseconds(200))
        #expect(!pids.contains(where: Self.runs))
    }

    @Test("正常返回了的命令用 nohup 留下的服务:收尾不碰它,也不为它等")
    func sparesServicesLeftBehind() async throws {
        let stage = try Stage()
        let result = await RunScriptTool(runner: stage.runner).execute(call("nohup sleep 40 > /dev/null 2>&1 & echo $! > a"))
        #expect(result.ok)
        let service = try #require(try await stage.pids("a").first)
        defer { kill(service, SIGKILL) }
        #expect(Self.runs(service))
        await stage.exit(grace: .seconds(50), within: .seconds(10))
        #expect(Self.runs(service))
    }

    @Test("收尾之后再起命令:起不来,说明是正在退出")
    func refusesNewCommands() async throws {
        let stage = try Stage()
        await stage.exit(grace: .seconds(1))
        let result = await RunScriptTool(runner: stage.runner).execute(call("touch started"))
        #expect(!result.ok && result.effect == .rejected && result.detail.contains("正在退出"))
        #expect(!FileManager.default.fileExists(atPath: stage.home.appendingPathComponent("started").path))
    }
}
