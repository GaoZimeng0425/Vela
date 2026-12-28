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
        #expect(await why(fixture, run(8) + "; cd R && bash clean.sh").isEmpty)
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

    @Test("归类到点后不再从脚本里认路径、往下读")
    func referencesShareTheTimeLimit() async throws {
        let fixture = try await ScriptFixture.shared()
        let reader = ScriptFileReader(home: fixture.home)
        let inspector = ScriptInspector(home: fixture.home, read: { reader.read($0, limit: $1) },
                                        isCommitted: { await reader.isCommitted($0) }, mask: { $0 },
                                        readTime: .seconds(30), gitTime: .seconds(30), classifyTime: .zero)
        let scripts = await inspector.inspect(fixture.expand("bash F/wrap3.sh"), from: fixture.home)
        #expect(scripts.unread.map(\.why) == [.unfinished])
        #expect(scripts.fingerprint?.contains("/F/clean.sh") == false)
    }

    @Test("通配符:对上的文件都看")
    func wildcard() async throws {
        let fixture = try await ScriptFixture.make()
        try fixture.put("F/g/a.sh", "echo 1\n")
        try fixture.put("F/g/b.sh", ScriptFixture.clean)
        #expect(await fixture.inspect("bash F/g/*.sh").hits.map(\.path) == ["~/F/g/b.sh"])
    }

    @Test("对上的文件名自己带 * ?:当实路径读,不再展开")
    func matchedNamesAreLiteral() async throws {
        let fixture = try await ScriptFixture.make()
        try fixture.put("F/odd/a?.sh", ScriptFixture.clean)
        let scripts = await fixture.inspect("bash F/odd/*.sh")
        #expect(scripts.hits.map(\.path) == ["~/F/odd/a?.sh"] && scripts.hits.map(\.line) == [5])
        #expect(scripts.unread.isEmpty && fixture.pops("bash F/odd/*.sh", scripts))
    }

    @Test("认不准在哪个目录时,几个候选里在的都读", arguments: [
        "cd a && (cd lib && ./x.sh) && ./x.sh", "cd a && cd lib && cd - && ./x.sh", "cd a && pushd lib && popd && ./x.sh",
        "cd a && (cd lib && ls) && bash *.sh",
    ], ["p/a/x.sh", "p/a/lib/x.sh"])
    func everyCandidate(command: String, dangerous: String) async throws {
        let fixture = try await ScriptFixture.make()
        try fixture.put("F/p/a/x.sh", "echo 1\n")
        try fixture.put("F/p/a/lib/x.sh", "echo 2\n")
        try fixture.put("F/" + dangerous, ScriptFixture.clean)
        let scripts = await fixture.inspector().inspect(command, from: fixture.loose + "/p")
        #expect(scripts.hits.map(\.path) == ["~/F/" + dangerous])
    }

    @Test("普通的 cd 之后只读那个目录里的,不去读起点目录的同名文件")
    func plainDirectoryChange() async throws {
        let fixture = try await ScriptFixture.make()
        try fixture.put("F/q/sub/x.sh", "echo 1\n")
        try fixture.put("F/q/x.sh", ScriptFixture.clean)
        let scripts = await fixture.inspector().inspect("cd sub && ./x.sh", from: fixture.loose + "/q")
        #expect(scripts.hits.isEmpty)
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
