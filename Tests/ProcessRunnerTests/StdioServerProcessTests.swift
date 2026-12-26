import Foundation
import Synchronization
import Testing
import TestWaits
@testable import ProcessRunner

private final class Count: Sendable {
    let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func add(_ line: String) { lines.withLock { $0.append(line) } }
}

private func start(_ script: String, into count: Count) throws -> StdioServerProcess {
    let process = StdioServerProcess(onLine: count.add)
    _ = try process.start(command: "/bin/sh", arguments: ["-c", script], environment: [:], currentDirectory: nil,
                          mergesOutput: true, onExit: { _ in })
    return process
}

@Suite("LineBuffer:拼行")
struct LineBufferTests {
    @Test("一直不换行:攒着的字节有上限,超出的丢掉,换行之后照常")
    func boundedWithoutNewline() {
        var buffer = LineBuffer(characters: 400)
        let chunk = [UInt8](repeating: UInt8(ascii: "a"), count: 65536)
        for _ in 0..<200 {
            #expect(buffer.append(chunk).isEmpty)
            #expect(buffer.bufferedBytes <= 401 * 4)
        }
        #expect(buffer.append(Array("tail\nnext\n".utf8)) == [String(repeating: "a", count: 400) + "…", "next"])
    }

    @Test("\\r\\n、空行、断在字中间的多字节字、没换行的最后一行")
    func splitting() {
        var buffer = LineBuffer(characters: 400)
        let bytes = Array("一\r\n\n二".utf8)
        var lines: [String] = []
        for byte in bytes {
            lines += buffer.append([byte])
        }
        #expect(lines == ["一"])
        #expect(buffer.finish() == "二")
        #expect(buffer.finish() == nil)
    }
}

@Suite("StdioServerProcess:读日志", .serialized, .timeLimit(.minutes(1)))
struct StdioServerProcessTests {
    @Test("一个进程不出声,别的进程的输出照样读得到")
    func quietOneDoesNotStallOthers() async throws {
        let quiet = try (0..<24).map { _ in try start("exec sleep 20", into: Count()) }
        let count = Count()
        let chatty = try start("/usr/bin/seq 20000", into: count)
        #expect(await TestWaits.until(within: .seconds(10)) { count.all.count == 20000 })
        for process in quiet + [chatty] {
            await process.stop()
        }
    }

    @Test("退出后等得到最后一行,没换行的也在")
    func lastLineAfterExit() async throws {
        let count = Count()
        let process = try start("printf 'one\\ntwo'", into: count)
        #expect(await TestWaits.until { process.hasExited })
        await process.waitForStderr(for: .seconds(5))
        #expect(process.stderrTail() == ["one", "two"])
    }
}
