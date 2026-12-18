import Foundation
import Testing
import TestWaits
@testable import ProcessRunner

/// 真子进程(/bin/echo、/bin/sh、/bin/sleep):输出读回、超时后子进程确实被杀。几百毫秒内跑完。
/// 「被杀」等内核的进程退出通知(kqueue NOTE_EXIT),不按时长睡;返回快慢是墙钟比较,只在 VELA_PERF_TESTS=1 时查
@Suite(.timeLimit(.minutes(1)))
struct SystemProcessTests {
    private static let perf = ProcessInfo.processInfo.environment["VELA_PERF_TESTS"] == "1"

    /// 等进程退出,最多 `limit`:没被杀就等不到,到点报红(这个等待自己带上限,不靠套件时限)
    private static func waitForExit(_ pid: pid_t, within limit: Duration = .seconds(10),
                                    sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(within: limit, sourceLocation: sourceLocation) { await unboundedWaitForExit(pid) }
    }

    /// 登记 kqueue 的 NOTE_EXIT 后阻塞在后台线程等;进程已经不在(登记即报 ESRCH)同样算退出
    private static func unboundedWaitForExit(_ pid: pid_t) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                let queue = kqueue()
                var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                                    fflags: NOTE_EXIT, data: 0, udata: nil)
                var event = kevent()
                _ = kevent(queue, &change, 1, &event, 1, nil)
                close(queue)
                continuation.resume()
            }
        }
    }

    /// 从命名管道读一行(写端关上即读完),最多 `limit`;开读端会阻塞到写端打开,所以放后台线程
    private static func readLine(fromFIFO path: String, within limit: Duration = .seconds(10),
                                 sourceLocation: SourceLocation = #_sourceLocation) async -> String? {
        await TestWaits.bounded(within: limit, sourceLocation: sourceLocation) { await unboundedReadLine(fromFIFO: path) }
    }

    private static func unboundedReadLine(fromFIFO path: String) async -> String {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            Thread.detachNewThread {
                let data = FileHandle(forReadingAtPath: path)?.readDataToEndOfFile() ?? Data()
                continuation.resume(returning: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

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
        let process = try SystemProcess(executable: "/bin/sleep", arguments: ["600"])
        let pid = process.processIdentifier
        let start = ContinuousClock.now
        await #expect(throws: ProcessRunError.timedOut) {
            try await process.output(within: .milliseconds(150))
        }
        if Self.perf { #expect(ContinuousClock.now - start < .seconds(1)) }
        await Self.waitForExit(pid)  // 睡 600 秒的进程退出了:被杀了(没被杀则等不到,这个等待自己到点报红)
    }

    @Test("忽略 TERM 的子孙进程:宽限期后整组强杀,一个都不留")
    func killsWholeGroupAfterGrace() async throws {
        // 子孙进程号经命名管道交回:读到它时 TERM 已被忽略、sleep 已起来,再开始计超时
        let fifo = FileManager.default.temporaryDirectory.appendingPathComponent("vela-fifo-\(UUID().uuidString)").path
        #expect(mkfifo(fifo, 0o600) == 0)
        defer { unlink(fifo) }
        let process = try SystemProcess(
            executable: "/bin/sh", arguments: ["-c", "trap '' TERM; sleep 600 & echo $! > '\(fifo)'; wait"],
            killGrace: .milliseconds(200))
        let group = process.processIdentifier
        let line = try #require(await Self.readLine(fromFIFO: fifo))
        let child = try #require(pid_t(line))
        await #expect(throws: ProcessRunError.timedOut) {
            try await process.output(within: .milliseconds(100))
        }
        // 组长不理 TERM、子孙要睡 600 秒(超过 1 分钟时限):两个都退出了,只能是宽限期后整组被强杀
        await Self.waitForExit(group)
        await Self.waitForExit(child)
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
