import Foundation
import Testing
@testable import ProcessRunner

/// 真子进程(/bin/echo、/bin/sh、/bin/sleep):输出读回、超时后子进程确实被杀。几百毫秒内跑完。
struct SystemProcessTests {
    @Test("读回 stdout 与退出码")
    func readsStdout() async throws {
        let process = try SystemProcess(executable: "/bin/echo", arguments: ["你好 vela"])
        let output = try await process.output(within: .seconds(5))
        #expect(output == ProcessOutput(exitCode: 0, stdout: "你好 vela\n", stderr: ""))
    }

    @Test("stderr 与非零退出码分开读回")
    func readsStderrAndExitCode() async throws {
        let process = try SystemProcess(executable: "/bin/sh", arguments: ["-c", "echo oops >&2; exit 3"])
        let output = try await process.output(within: .seconds(5))
        #expect(output.exitCode == 3)
        #expect(output.stderr == "oops\n")
    }

    @Test("指定工作目录;stdout / stderr 合并成一路(按写入顺序)")
    func currentDirectoryAndMergedOutput() async throws {
        let process = try SystemProcess(
            executable: "/bin/sh", arguments: ["-c", "pwd; echo err >&2; echo out"],
            currentDirectory: URL(fileURLWithPath: "/usr"), mergeOutput: true)
        let output = try await process.output(within: .seconds(5))
        #expect(output == ProcessOutput(exitCode: 0, stdout: "/usr\nerr\nout\n", stderr: ""))
    }

    @Test("超时:立即返回,子进程随后确实不在了")
    func timeoutKillsChild() async throws {
        let process = try SystemProcess(executable: "/bin/sleep", arguments: ["30"])
        let pid = process.processIdentifier
        let start = ContinuousClock.now
        await #expect(throws: ProcessRunError.timedOut) {
            try await process.output(within: .milliseconds(150))
        }
        #expect(ContinuousClock.now - start < .seconds(1))
        try await Task.sleep(for: .milliseconds(300))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test("忽略 TERM 的子孙进程:宽限期后整组强杀,一个都不留")
    func killsWholeGroupAfterGrace() async throws {
        let process = try SystemProcess(
            executable: "/bin/sh", arguments: ["-c", "trap '' TERM; sleep 30 & wait"], killGrace: .milliseconds(200))
        let group = process.processIdentifier
        await #expect(throws: ProcessRunError.timedOut) {
            try await process.output(within: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(800))
        #expect(kill(-group, 0) == -1 && errno == ESRCH)
    }

    @Test("输出只留尾部:超过上限的头部丢掉,内存不随输出无限涨")
    func keepsOnlyOutputTail() async throws {
        let process = try SystemProcess(
            executable: "/bin/sh", arguments: ["-c", "head -c 3000000 /dev/zero | tr '\\0' a; echo END"],
            outputLimitBytes: 100_000)
        let output = try await process.output(within: .seconds(10))
        #expect(output.stdout.utf8.count <= 100_000)
        #expect(output.stdout.hasSuffix("aaaEND\n"))
    }

    @Test("标准输入是空设备:读 stdin 的命令立即读到结束,不会挂住")
    func stdinIsNullDevice() async throws {
        let process = try SystemProcess(executable: "/bin/cat", arguments: [])
        let output = try await process.output(within: .seconds(2))
        #expect(output == ProcessOutput(exitCode: 0, stdout: "", stderr: ""))
    }

    @Test("可执行文件不存在 → 启动失败")
    func launchFailure() {
        #expect(throws: ProcessRunError.self) {
            _ = try SystemProcess(executable: "/nonexistent/tool", arguments: [])
        }
    }
}
