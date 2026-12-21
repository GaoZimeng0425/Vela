import Foundation
import Testing
import ProcessRunner
import TestWaits
@testable import CommonTools

/// open_app 路径上的三处子进程等待(open -a / open <路径> / mdfind)都有上限:
/// 到上限就按既定语义返回、卡住的子进程不留尸。用例里的等待上限给到 300ms 量级,
/// 外层 TestWaits.bounded 只作挂起防护(比它宽得多);「子进程没了」等内核退出通知
/// (kqueue NOTE_EXIT),一律不比墙钟快慢。起进程经注入点换成测试指定的真进程
/// (/bin/sleep 30 会卡住等上限;/bin/echo、刷屏的 /bin/sh 测输出挑行与大输出),
/// 不真启应用,也不发任何合成输入。
@Suite("OpenAppTimeouts", .timeLimit(.minutes(1)))
struct OpenAppTimeoutTests {
    /// 用例自己的等待上限(生产上限是 10s 量级,测试要快,经参数注入)
    private static let testTimeout = Duration.milliseconds(300)

    /// 拦下工具要起的那条命令,换成 init 里指定的真进程;起过的进程登记在案供尸检
    private final class RecordingSpawn: @unchecked Sendable {
        private let lock = NSLock()
        private var spawned: [SystemProcess] = []
        private let executable: String
        private let arguments: [String]

        init(executable: String, arguments: [String]) {
            self.executable = executable
            self.arguments = arguments
        }

        var spawn: OpenAppTool.SpawnProcess {
            { [self] _, _ in
                let process = try SystemProcess(executable: executable, arguments: arguments)
                lock.withLock { spawned.append(process) }
                return process
            }
        }

        var pids: [Int32] { lock.withLock { spawned.map(\.processIdentifier) } }
    }

    /// 等进程退出(被杀了就等得到):登记 NOTE_EXIT 阻塞等;已经不在(登记即 ESRCH)也算退出。
    /// 等不到由 TestWaits 记红(自己的等待带上限,不靠套件时限)
    private static func waitForExit(_ pid: pid_t) async {
        await TestWaits.bounded(within: .seconds(10)) {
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
    }

    @Test("open -a 上限到点:请求多半已送达 LaunchServices,按已打开返回,不留卡住的子进程")
    func openTimesOutAsOpened() async throws {
        let stuck = RecordingSpawn(executable: "/bin/sleep", arguments: ["30"])
        let result = await TestWaits.bounded(within: .seconds(10)) {
            await OpenAppTool.open("卡住的应用", spawn: stuck.spawn, timeout: Self.testTimeout)
        }
        #expect(result == .opened(appPath: nil))
        for pid in stuck.pids { await Self.waitForExit(pid) }
    }

    @Test("open <路径> 上限到点:按已打开(true)返回,不留卡住的子进程")
    func openPathTimesOutAsOpened() async throws {
        let stuck = RecordingSpawn(executable: "/bin/sleep", arguments: ["30"])
        let result = await TestWaits.bounded(within: .seconds(10)) {
            await OpenAppTool.openPath("/Applications/不存在.app", spawn: stuck.spawn, timeout: Self.testTimeout)
        }
        #expect(result == true)
        for pid in stuck.pids { await Self.waitForExit(pid) }
    }

    @Test("mdfind 上限到点:按查询失败(nil)返回,不留卡住的子进程")
    func spotlightTimesOutAsNil() async throws {
        let stuck = RecordingSpawn(executable: "/bin/sleep", arguments: ["30"])
        let result = await TestWaits.bounded(within: .seconds(10)) {
            await OpenAppTool.spotlightAppPath(named: "卡住的应用", spawn: stuck.spawn, timeout: Self.testTimeout)
                .map { "查到:\($0)" } ?? "nil(按查询失败返回)"
        }
        #expect(result == "nil(按查询失败返回)")
        for pid in stuck.pids { await Self.waitForExit(pid) }
    }

    @Test("会话被打断(open -a 等待中取消):按已打开返回,不再走回退,子进程不留尸")
    func openCancelledAsOpened() async throws {
        let stuck = RecordingSpawn(executable: "/bin/sleep", arguments: ["30"])
        let task = Task { await OpenAppTool.open("卡住的应用", spawn: stuck.spawn, timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(150))  // 先让它起进程、进等待;取消早到也同理(onCancel 立即触发终止)
        task.cancel()
        let result = await TestWaits.bounded(within: .seconds(10)) { await task.value }
        #expect(result == .opened(appPath: nil))
        #expect(stuck.pids.count == 1)  // 取消后没再走目录扫描 / mdfind 回退,只起过被拦的这一个
        for pid in stuck.pids { await Self.waitForExit(pid) }
    }

    @Test("mdfind 输出挑行:stdout 里挑出以 .app 结尾的那行(注入 echo,不依赖本机 Spotlight 索引)")
    func spotlightPicksDotAppLine() async throws {
        // 三行假路径:第一行以 .app 结尾,第二行以 App 结尾但没有点(不能误中),第三行无关
        let echo = RecordingSpawn(executable: "/bin/echo",
                                  arguments: ["/Applications/Fake.app\n/Users/Shared/NotAnApp\n/trailing/word"])
        let result = await TestWaits.bounded(within: .seconds(10)) {
            await OpenAppTool.spotlightAppPath(named: "无关名字", spawn: echo.spawn, timeout: .seconds(5))
        }
        #expect(result == "/Applications/Fake.app")
    }

    @Test("mdfind 输出很大不挂死:注入刷屏进程(写满 64KB 管道的量),按时返回、读回非空、子进程没了")
    func spotlightLargeOutputReturns() async throws {
        // 200 万字节刷屏 + 裸 echo 收掉截断的半行 + 末尾一行 .app:SystemProcess 并发读输出,
        // 写满管道不再互相等死(旧写法等退出后才读,这个量级在本机实测挂死);
        // 输出只留尾部 1MB 也照样挑得出最后一行
        let flood = RecordingSpawn(executable: "/bin/sh",
                                   arguments: ["-c", "yes 'x: 0123456789' | head -c 2000000; echo; echo DONE.app"])
        let result = await TestWaits.bounded(within: .seconds(20)) {
            await OpenAppTool.spotlightAppPath(named: "无关名字", spawn: flood.spawn, timeout: .seconds(15))
        }
        #expect(result == "DONE.app")
        for pid in flood.pids { await Self.waitForExit(pid) }
    }
}
