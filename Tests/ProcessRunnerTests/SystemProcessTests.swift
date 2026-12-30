import Foundation
import Synchronization
import Testing
import TestTempRoot
import TestWaits
@testable import ProcessRunner

/// 真子进程(/bin/echo、/bin/sh、/bin/sleep):输出读回、超时后子进程确实被杀。几百毫秒内跑完;
/// 占满全局线程池的回归用例(等待不排池、宽限后的强制结束不排池,ADR-0058)要几秒。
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
        await Self.waitForExit(pid) // 睡 600 秒的进程退出了:被杀了(没被杀则等不到,这个等待自己到点报红)
    }

    @Test("忽略 TERM 的子孙进程:宽限期后整组强杀,一个都不留")
    func killsWholeGroupAfterGrace() async throws {
        // 子孙进程号经命名管道交回:读到它时 TERM 已被忽略、sleep 已起来,再开始计超时
        let fifo = TestTempRoot.url.appendingPathComponent("vela-fifo-\(UUID().uuidString)").path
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

    // MARK: - 等待与读管道不占共享线程池、宽限后强制结束的计时不排池(ADR-0058 验收 1–4)

    /// 占满全局池的占法(照 AttachmentInterruptTests 的写法):信号量挂住 64 个 utility 块,测试收尾放行
    private static func exhaustGlobalPool() -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        for _ in 0..<64 { DispatchQueue.global(qos: .utility).async { gate.wait() } }
        return gate
    }

    /// 验收 1(回归核心,改前必红):先照验收 4 的占法把池占满(exhaustGlobalPool,确定性的,不再靠睡),
    /// 再把 70 个不合并输出的 /bin/sleep 全部挂上 waitForExit。过去的实现读输出与等退出都排在池上,
    /// 池被占块挂满时一个等待都动不了(必红,一个等待都没挂上也红);现在的实现等待挂续体、不排池,
    /// 整组终止后 70 个全部在池被占满的情况下自行收尾。收尾整组终止、kqueue 等退出,一个不留
    @Test("等待子进程不占共享池:70 个全部挂上等,占满池时自行收尾")
    func waitingLeavesGlobalPoolFree() async throws {
        let gate = Self.exhaustGlobalPool()
        defer { for _ in 0..<64 { gate.signal() } }
        var processes: [SystemProcess] = []
        defer { processes.forEach { $0.terminate() } } // 终止幂等:中途起不来时,已起的这些也有兜底;正常收尾在下面
        for _ in 0..<70 {
            processes.append(try SystemProcess(executable: "/bin/sleep", arguments: ["600"], killGrace: .milliseconds(200)))
        }
        let finished = Mutex(0)
        for process in processes {
            Task { _ = await process.waitForExit(); finished.withLock { $0 += 1 } }
        }
        // 整组终止(sleep 对 TERM 认账)
        processes.forEach { $0.terminate() }
        // 70 个等待全部自行收尾:过去的实现排在池上的读与等待没有线程可跑,要等放行占块的信号才动,5 秒到点红
        #expect(await TestWaits.until(within: .seconds(5), every: .milliseconds(50)) { finished.withLock { $0 } == 70 },
                "70 个等待没全部收尾:等待排在池上,被占位挤住了")
        // 收尾:kqueue 等全部退出(整组终止已在上面与 defer 发过)
        for process in processes { await Self.waitForExit(process.processIdentifier) }
    }

    /// 验收 2:同一个子进程并发三个 waitForExit,三处拿到同一份退出码与输出;退出之后再等也立刻拿到。
    /// 过去的实现两个等待者并发会把两路输出读岔
    @Test("多个等待者:并发三处等,同一份结果;退出之后再等立刻拿到")
    func multipleWaitersShareOneResult() async throws {
        let process = try SystemProcess(
            executable: "/bin/sh", arguments: ["-c", "sleep 0.3; echo 一; echo 二 >&2; exit 7"])
        let expected = ProcessOutput(exitCode: 7, stdout: "一\n", stderr: "二\n")
        let waits = (0..<3).map { _ in Task { await process.waitForExit() } }
        let first = await TestWaits.value(waits[0], within: .seconds(5))
        let second = await TestWaits.value(waits[1], within: .seconds(5))
        let third = await TestWaits.value(waits[2], within: .seconds(5))
        #expect(first == expected)
        #expect(second == expected)
        #expect(third == expected)
        // 退出之后再等:立刻拿到同一份
        let late = await TestWaits.bounded(within: .seconds(5)) { await process.waitForExit() }
        #expect(late == expected)
    }

    /// 验收 3:子孙攥着写端不放时,组长退出了等待也不回(退出 + 两路都到 EOF 才算完);
    /// 整组终止(TERM 不理、宽限后 SIGKILL)后等待收场,不留进程
    @Test("子孙攥着写端:退出没到头不算完,整组终止后才收场")
    func grandchildrenHoldingPipesKeepWaiting() async throws {
        // 子孙进程号经命名管道交回:读到它时 sleep 已起来、握住了两路的写端(照 killsWholeGroupAfterGrace 的写法)
        let fifo = TestTempRoot.url.appendingPathComponent("vela-fifo-\(UUID().uuidString)").path
        #expect(mkfifo(fifo, 0o600) == 0)
        defer { unlink(fifo) }
        let process = try SystemProcess(
            executable: "/bin/sh", arguments: ["-c", "trap '' TERM; sleep 600 & echo $! > '\(fifo)'; exit 0"],
            killGrace: .milliseconds(300))
        defer { process.terminate() } // 终止幂等:下面的 #require 中途断掉时,不理 TERM 的子孙也有整组终止兜着;正常路径下面已终止过,再发一次是无害的空操作
        let group = process.processIdentifier
        let line = try #require(await Self.readLine(fromFIFO: fifo))
        let child = try #require(pid_t(line))
        let finished = Mutex(false)
        let wait = Task {
            let output = await process.waitForExit()
            finished.withLock { $0 = true }
            return output
        }
        // 组长秒退,子孙攥着写端:上限内不回。不用 TestWaits:不回是预期,到点记失败就错了,这里用有界的睡
        try await Task.sleep(for: .seconds(1))
        #expect(!finished.withLock { $0 }, "子孙攥着写端时 waitForExit 提前回来了")
        // 整组终止:组长不在了,TERM 发给组里不理它的子孙,宽限后 SIGKILL;写端关上,等待收场
        process.terminate()
        let output = try #require(await TestWaits.value(wait, within: .seconds(5)))
        #expect(output == ProcessOutput(exitCode: 0, stdout: "", stderr: ""))
        await Self.waitForExit(group)
        await Self.waitForExit(child)
    }

    /// 验收 4:池被占满(带上限的占法,到点放行)时 terminate 的补杀计时仍发出——不理 TERM 的进程在宽限后消失。
    /// 过去补杀排在共享池的 asyncAfter 上,池满时发不出
    @Test("池被占满时补杀仍发出:不理 TERM 的进程宽限后消失")
    func killGraceFiresWithPoolExhausted() async throws {
        let gate = Self.exhaustGlobalPool()
        defer { for _ in 0..<64 { gate.signal() } }
        try await Task.sleep(for: .seconds(1)) // 等它们各自进入等待(全量并行、机器吃紧时线程起得慢)
        // 包在一层不理 TERM 的 shell 里:补杀不发它就一直在,光是 TERM 杀不死它,这才有区分度
        let process = try SystemProcess(
            executable: "/bin/sh", arguments: ["-c", "trap '' TERM; sleep 600"], killGrace: .milliseconds(300))
        let pid = process.processIdentifier
        process.terminate()
        await Self.waitForExit(pid, within: .seconds(10))
    }
}
