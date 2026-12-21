import Foundation
import Testing
import ProcessRunner
import TestWaits
@testable import CommonTools

/// open_app 路径上的三处子进程等待(open -a / open <路径> / mdfind)都有上限:
/// 到上限就按既定语义返回、卡住的子进程不留尸。用例里的等待上限给到 300ms 量级,
/// 外层 TestWaits.bounded 只作挂起防护(比它宽得多);「子进程没了」等内核退出通知
/// (kqueue NOTE_EXIT),一律不比墙钟快慢。起进程经注入点换成会卡住的真进程(/bin/sleep 30),
/// 不真启应用,也不发任何合成输入。
@Suite("OpenAppTimeouts", .timeLimit(.minutes(1)))
struct OpenAppTimeoutTests {
    /// 用例自己的等待上限(生产上限是 10s 量级,测试要快,经参数注入)
    private static let testTimeout = Duration.milliseconds(300)

    /// 拦下工具要起的那条命令,换成 sleep 30(会卡住等上限的那个);起过的进程登记在案供尸检
    private final class StuckSpawn: @unchecked Sendable {
        private let lock = NSLock()
        private var spawned: [SystemProcess] = []

        var spawn: OpenAppTool.SpawnProcess {
            { _, _ in
                let process = try SystemProcess(executable: "/bin/sleep", arguments: ["30"])
                self.lock.withLock { self.spawned.append(process) }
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
        let stuck = StuckSpawn()
        let result = await TestWaits.bounded(within: .seconds(10)) {
            await OpenAppTool.open("卡住的应用", spawn: stuck.spawn, timeout: Self.testTimeout)
        }
        #expect(result == .opened(appPath: nil))
        for pid in stuck.pids { await Self.waitForExit(pid) }
    }

    @Test("open <路径> 上限到点:按已打开(true)返回,不留卡住的子进程")
    func openPathTimesOutAsOpened() async throws {
        let stuck = StuckSpawn()
        let result = await TestWaits.bounded(within: .seconds(10)) {
            await OpenAppTool.openPath("/Applications/不存在.app", spawn: stuck.spawn, timeout: Self.testTimeout)
        }
        #expect(result == true)
        for pid in stuck.pids { await Self.waitForExit(pid) }
    }

    @Test("mdfind 上限到点:按查询失败(nil)返回,不留卡住的子进程")
    func spotlightTimesOutAsNil() async throws {
        let stuck = StuckSpawn()
        let result = await TestWaits.bounded(within: .seconds(10)) {
            await OpenAppTool.spotlightAppPath(named: "卡住的应用", spawn: stuck.spawn, timeout: Self.testTimeout)
                .map { "查到:\($0)" } ?? "nil(按查询失败返回)"
        }
        #expect(result == "nil(按查询失败返回)")
        for pid in stuck.pids { await Self.waitForExit(pid) }
    }

    @Test("mdfind 真查询(只读):中文名命中 .app 路径(这台机器上系统 App 只有中文名建了索引)")
    func spotlightRealQuery() async throws {
        let result = await TestWaits.bounded(within: .seconds(20)) {
            await OpenAppTool.spotlightAppPath(named: "备忘录").map { "found:\($0)" } ?? "nil(没查到)"
        }
        #expect(result?.hasPrefix("found:") == true)
        #expect(result?.hasSuffix(".app") == true)
    }

    @Test("mdfind 输出很大(命中全机应用包):输出并发读,按时返回且读回非空,不再有写满管道的互相等死")
    func spotlightLargeOutputReturns() async throws {
        // 拦下显示名查询、换成只读宽查询(本机命中几百条),逼出大输出
        let broadQuery = "kMDItemContentType == 'com.apple.application-bundle'"
        let spawn: OpenAppTool.SpawnProcess = { _, _ in try SystemProcess(executable: "/usr/bin/mdfind", arguments: [broadQuery]) }
        let result = await TestWaits.bounded(within: .seconds(20)) {
            await OpenAppTool.spotlightAppPath(named: "无关名字", spawn: spawn, timeout: .seconds(15))
                .map { "found:\($0)" } ?? "nil(没查到)"
        }
        #expect(result?.hasPrefix("found:") == true)
        #expect(result?.hasSuffix(".app") == true)
    }
}
