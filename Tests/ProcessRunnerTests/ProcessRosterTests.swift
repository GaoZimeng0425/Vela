import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import ProcessRunner

/// 退出收尾的名册:在册的整组终止、走干净才返回;跑完的不碰;收尾之后起不来。
/// 都是真子进程,每个自己有上限(40 秒),测试红了也不留人
@Suite("子进程名册:退出时收掉还在跑的", .timeLimit(.minutes(1)))
struct ProcessRosterTests {
    /// 起过的进程号(几个任务一起记)
    private final class Pids: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [pid_t] = []
        func add(_ pid: pid_t) { lock.withLock { items.append(pid) } }
        var all: [pid_t] { lock.withLock { items } }
    }

    /// 还在跑(僵尸不算)
    private static func runs(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0
    }

    /// 收尾会堵住线程,放到后台线程上跑;`limit` 内没返回就红
    private static func terminateAll(_ roster: ProcessRoster, grace: Duration, within limit: Duration = .seconds(20),
                                     sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(within: limit, sourceLocation: sourceLocation) {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    roster.terminateAll(grace: grace)
                    continuation.resume()
                }
            }
        }
    }

    /// 命令把进程号写进 `$PIDS` 这个文件(先写旁边再改名,读到的一定是全的);等它出现、读回来
    private static func pids(in file: URL) async throws -> [pid_t] {
        #expect(await TestWaits.until(within: .seconds(20)) { FileManager.default.fileExists(atPath: file.path) })
        return try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
    }

    private static func pidFile() -> URL { TestTempRoot.url.appendingPathComponent("roster-\(UUID().uuidString)") }

    private static func shell(_ command: String, pids: URL, killGrace: Duration = .seconds(1)) throws -> SystemProcess {
        try SystemProcess(executable: "/bin/sh", arguments: ["-c", command], environment: ["PIDS": pids.path],
                          mergeOutput: true, killGrace: killGrace)
    }

    @Test("没有在跑的:立刻返回,不等宽限期")
    func returnsAtOnceWhenEmpty() async throws {
        let roster = ProcessRoster()
        let output = try await roster.output(within: .seconds(20)) {
            try SystemProcess(executable: "/bin/echo", arguments: ["跑完了"])
        }
        #expect(output.stdout == "跑完了\n")
        await Self.terminateAll(roster, grace: .seconds(50), within: .seconds(10))
    }

    @Test("shell 自己退了、它起的子进程还占着输出:命令还没算跑完,收尾时一起收掉")
    func collectsChildrenOfExitedShell() async throws {
        let roster = ProcessRoster(), file = Self.pidFile()
        let running = Task {
            try await roster.output(within: .seconds(40)) { try Self.shell("sleep 40 & echo $$ $! > $PIDS.part; mv $PIDS.part $PIDS", pids: file) }
        }
        let started = try await Self.pids(in: file)
        try #require(started.count == 2)
        #expect(await TestWaits.until { !Self.runs(started[0]) })
        #expect(Self.runs(started[1]))

        await Self.terminateAll(roster, grace: .seconds(10))
        #expect(!Self.runs(started[1]))
        await #expect(throws: CancellationError.self) { try await TestWaits.result(running) }
    }

    @Test("刚被取消、还没走的也在册:强杀没轮到就退出,收尾把它收掉")
    func collectsCancelledButStillAlive() async throws {
        let roster = ProcessRoster(), file = Self.pidFile()
        // 不理 TERM、自己那一下强杀排在 60 秒后:取消之后它一定还活着
        let running = Task {
            try await roster.output(within: .seconds(40)) {
                try Self.shell("trap '' TERM; sleep 40 & echo $$ $! > $PIDS.part; mv $PIDS.part $PIDS; wait", pids: file, killGrace: .seconds(60))
            }
        }
        let started = try await Self.pids(in: file)
        try #require(started.count == 2)
        running.cancel()
        await #expect(throws: CancellationError.self) { try await TestWaits.result(running) }
        #expect(started.allSatisfy(Self.runs))

        await Self.terminateAll(roster, grace: .milliseconds(100))
        #expect(!started.contains(where: Self.runs))
    }

    @Test("收尾开始之后再起:起不来,也没有真的起过")
    func refusesAfterClosing() async {
        let roster = ProcessRoster(), launched = Pids()
        await Self.terminateAll(roster, grace: .seconds(1))
        await #expect(throws: ProcessRunError.self) {
            try await roster.output(within: .seconds(5)) {
                let process = try SystemProcess(executable: "/bin/sleep", arguments: ["40"])
                launched.add(process.processIdentifier)
                return process
            }
        }
        #expect(launched.all.isEmpty)
    }

    @Test("一边起一边收尾:起来了的一个不漏,收尾返回时都没了")
    func leavesNoneBehindWhenRacing() async {
        let roster = ProcessRoster(), launched = Pids()
        let tasks = (0..<40).map { _ in
            Task<ProcessOutput, any Error> {
                try await roster.output(within: .seconds(40)) {
                    let process = try SystemProcess(executable: "/bin/sleep", arguments: ["40"])
                    launched.add(process.processIdentifier)
                    return process
                }
            }
        }
        #expect(await TestWaits.until(within: .seconds(20), every: .milliseconds(1)) { launched.all.count >= 3 })
        await Self.terminateAll(roster, grace: .seconds(10))
        let survivors = launched.all.filter(Self.runs)
        #expect(survivors.isEmpty)
        for task in tasks { await #expect(throws: (any Error).self) { try await TestWaits.result(task) } }
        #expect(launched.all.filter(Self.runs).isEmpty, "收尾返回之后又冒出来的")
    }
}
