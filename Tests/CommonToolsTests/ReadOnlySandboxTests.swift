import AgentCore
import Foundation
import Testing
import TestTempRoot
@testable import CommonTools

/// 只读规划档的沙箱(ADR-0025 第 11 节),真起 sandbox-exec
@Suite(.timeLimit(.minutes(5)))
struct ReadOnlySandboxTests {
    private let folder: URL

    init() throws {
        folder = TestTempRoot.url.appendingPathComponent("vela-readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "内容".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    }

    private var runner: ShellScriptRunner {
        ShellScriptRunner(shell: "/bin/zsh", home: folder, sandbox: ScriptSandbox(environment: [:], home: folder))
    }

    private func run(_ command: String) async throws -> ScriptResult {
        try await ReadOnlyRun.$isOn.withValue(true) { try await runner.run(command: command, timeout: .seconds(60)) }
    }

    @Test("读得到;临时目录也写不进;不联网;动不了别的进程")
    func readsOnly() async throws {
        let path = folder.path
        #expect(try await run("cat '\(path)/a.txt'").output.contains("内容"))
        #expect(try await run("echo x > '\(path)/b'").exitCode != 0)
        #expect(!FileManager.default.fileExists(atPath: path + "/b"))
        #expect(try await run("/usr/bin/nc -l 127.0.0.1 0 -w 1").output.contains("not permitted"))
        #expect(try await run("kill -0 \(ProcessInfo.processInfo.processIdentifier)").exitCode != 0)
    }

    @Test("放后台的命令同样只读")
    func background() async throws {
        let jobs = ScriptJobs(runner: runner)
        let path = folder.path
        let job = await ReadOnlyRun.$isOn.withValue(true) { await jobs.start("echo x > '\(path)/c'") }
        guard case .finished(let exitCode, _) = await jobs.wait(job, for: .seconds(60)) else {
            Issue.record("应当跑完")
            return
        }
        #expect(exitCode != 0 && !FileManager.default.fileExists(atPath: path + "/c"))
    }
}
