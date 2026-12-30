import Darwin
import Foundation
import Synchronization
import Testing
import TestWaits
@testable import Plugins

@Suite("PluginProcess:起、停、日志", .serialized, .timeLimit(.minutes(5)))
struct PluginProcessTests {
    private final class Lines: Sendable {
        let values = Mutex<[String]>([])
        var all: [String] { values.withLock { $0 } }
        func add(_ line: String) { values.withLock { $0.append(line) } }
    }

    private func start(_ script: String, lines: Lines, exits: Lines) throws -> PluginProcess {
        try PluginProcess(.init(executable: "/bin/sh", arguments: ["-c", script], environment: ["GREETING": "hi"],
                                directory: URL(fileURLWithPath: "/tmp")),
                          onLine: { lines.add($0) }, onExit: { exits.add($0) })
    }

    private func isAlive(_ pid: String) -> Bool {
        pid_t(pid).map { kill($0, 0) == 0 } ?? false
    }

    @Test("标准输出与错误都进日志;环境变量只有给的;退了带退出码")
    func output() async throws {
        let (lines, exits) = (Lines(), Lines())
        let process = try start(#"echo "$GREETING ${HOME:-nohome}"; echo oops >&2; exit 3"#, lines: lines, exits: exits)
        #expect(await TestWaits.until { exits.all == ["退出了,退出码 3"] })
        #expect(Set(lines.all) == ["hi nohome", "oops"])
        await process.stop()
    }

    @Test("停:不理 SIGTERM 的连子孙一起收掉", arguments: [false, true])
    func stop(forExit: Bool) async throws {
        let (lines, exits) = (Lines(), Lines())
        let process = try start(#"trap '' TERM; sleep 600 & echo $!; i=0; while [ $i -lt 600 ]; do i=$((i+1)); sleep 1; done"#, lines: lines, exits: exits)
        #expect(await TestWaits.until { !lines.all.isEmpty })
        let child = try #require(lines.all.first)
        defer { if let pid = pid_t(child) { kill(pid, SIGKILL) } } // 没收掉时不留到它自己退
        #expect(isAlive(child))
        if forExit { PluginProcess.terminate([process]) } else { await process.stop() }
        #expect(await TestWaits.until { !isAlive(child) && !isAlive(String(process.processID)) })
    }

    @Test("停:组长自己退得快,它留下的子孙也收掉")
    func stopKillsWhatTheLeaderLeaves() async throws {
        let (lines, exits) = (Lines(), Lines())
        let process = try start("trap '' TERM; sleep 600 >/dev/null 2>&1 & echo $!; cat >/dev/null", lines: lines, exits: exits)
        #expect(await TestWaits.until { !lines.all.isEmpty })
        let child = try #require(lines.all.first)
        defer { if let pid = pid_t(child) { kill(pid, SIGKILL) } }
        #expect(isAlive(child))
        await process.stop()
        #expect(await TestWaits.until { !isAlive(child) })
    }

    @Test("关 stdin 就退的:停的时候自己退")
    func closesInput() async throws {
        let (lines, exits) = (Lines(), Lines())
        let process = try start("cat >/dev/null; echo bye", lines: lines, exits: exits)
        await process.stop()
        #expect(await TestWaits.until { lines.all == ["bye"] })
    }
}
