import AgentCore
import Foundation
import Testing
@testable import CommonTools

/// 没看完不许静默放过(ADR-0025 第 9 节):哪些算没看完、哪些不算。样例只读不跑
@Suite("审批:脚本没看完", .serialized, .timeLimit(.minutes(2)))
struct ScriptUnreadTests {
    private func why(_ fixture: ScriptFixture, _ command: String) async -> [ScriptInspection.Unread.Why] {
        let scripts = await fixture.inspect(command)
        #expect(scripts.unread.isEmpty || fixture.pops(command, scripts))
        return scripts.unread.map(\.why)
    }

    @Test("太长、超长的行、解释器跑的二进制都要问")
    func unreadable() async throws {
        let fixture = try await ScriptFixture.make()
        try fixture.put("F/long.sh", String(repeating: "echo 1\n", count: 10_000))
        try fixture.put("F/wide.sh", "echo " + String(repeating: "x", count: 9_000) + "; rm -rf y\n")
        #expect(await why(fixture, "bash F/long.sh") == [.tooLong])
        #expect(await why(fixture, "bash F/wide.sh") == [.unfinished])
        #expect(await why(fixture, "bash F/bin.dat") == [.binary])
        #expect(await why(fixture, "F/bin.dat").isEmpty)
        #expect(await why(fixture, "bash F/missing.sh").isEmpty)
    }

    @Test("第 9 个起只问提交过没有:提交过的不弹,问不过来的算没看完")
    func manyScripts() async throws {
        let fixture = try await ScriptFixture.make()
        for index in 1...45 { try fixture.put("F/n\(index).sh", "echo \(index)\n") }
        // 命令本身要短:太长的会在归类之前就被拦下
        let run = { (count: Int) in "cd F && " + (1...count).map { "bash n\($0).sh" }.joined(separator: "; ") }
        #expect(await why(fixture, run(8)).isEmpty)
        #expect(await why(fixture, run(8) + "; cd \(fixture.repo) && bash clean.sh").isEmpty)
        #expect(await why(fixture, run(45)) == [.tooMany])
    }

    @Test("归类到点:不留半截结果,两次一样")
    func classificationTimesOut() async throws {
        let fixture = try await ScriptFixture.shared()
        let reader = ScriptFileReader(home: fixture.home)
        let inspector = ScriptInspector(home: fixture.home, read: { reader.read($0, limit: $1) },
                                        isCommitted: { await reader.isCommitted($0) }, mask: { $0 },
                                        readTime: .seconds(30), gitTime: .seconds(30), classifyTime: .zero)
        let command = fixture.expand("bash F/clean.sh")
        let first = await inspector.inspect(command, from: fixture.home)
        #expect(first.hits.isEmpty && first.unread.map(\.why) == [.unfinished])
        #expect(await inspector.inspect(command, from: fixture.home) == first)
        #expect(await fixture.inspect("bash F/clean.sh").fingerprint != first.fingerprint)
    }

    @Test("通配符:对上的文件都看")
    func wildcard() async throws {
        let fixture = try await ScriptFixture.make()
        try fixture.put("F/g/a.sh", "echo 1\n")
        try fixture.put("F/g/b.sh", ScriptFixture.clean)
        #expect(await fixture.inspect("bash F/g/*.sh").hits.map(\.path) == ["~/F/g/b.sh"])
    }

    @Test("太大没算编号的文件:修改时间改回去也认得出换过")
    func largeStampIncludesChangeTime() async throws {
        let fixture = try await ScriptFixture.make()
        let path = fixture.loose + "/huge.sh"
        let size = ScriptFileReader.hashLimit + 1
        let past = Date(timeIntervalSince1970: 1_000_000)
        let reader = ScriptFileReader(home: fixture.home)
        var stamps: [String] = []
        for letter in ["a", "b"] {
            try fixture.put("F/huge.sh", String(repeating: letter, count: size))
            try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: path)
            stamps.append(try #require(reader.read([path], limit: 10)).stamp)
        }
        #expect(stamps[0] != stamps[1])
    }
}
