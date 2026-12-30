import Foundation
import Testing
import TestTempRoot
@testable import Session

/// 旧数据目录 → ~/.vela 的一次性搬迁(ADR-0020)。
@Suite("DataHomeMigration", .timeLimit(.minutes(5)))
struct DataHomeMigrationTests {
    private let fm = FileManager.default

    private func dirs() -> (legacy: URL, root: URL) {
        let base = TestTempRoot.url.appendingPathComponent("vela-migrate-\(UUID().uuidString)")
        return (base.appendingPathComponent("Application Support/Vela"), base.appendingPathComponent(".vela"))
    }

    private func write(_ text: String, _ url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func mode(_ url: URL) throws -> Int? {
        try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test("正常搬迁:三项搬到新目录,退役文件删除,旧目录搬空即删;新目录 0700")
    func movesEverything() throws {
        let (legacy, root) = dirs()
        try write(#"{"days":{"2026-10-20":{"sessions":5,"characters":53}}}"#, legacy.appendingPathComponent("usage-stats.json"))
        try write("hello", legacy.appendingPathComponent("asr-corpus/01.txt"))
        try write("{\"e\":1}\n", legacy.appendingPathComponent("events.jsonl"))
        try write("{}", legacy.appendingPathComponent("last-session.json"))
        try write("", legacy.appendingPathComponent(".DS_Store"))

        DataHomeMigration.run(from: legacy, to: root)

        #expect(try read(root.appendingPathComponent("asr-corpus/01.txt")) == "hello")
        #expect(try read(root.appendingPathComponent("events.jsonl")) == "{\"e\":1}\n")
        #expect(fm.fileExists(atPath: root.appendingPathComponent("usage-stats.json").path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("last-session.json").path))
        #expect(!fm.fileExists(atPath: legacy.path))
        #expect(try mode(root) == 0o700)
    }

    @Test("目标已存在:用量按天相加、语料逐个合并(同名不覆盖、旧的留原处)、事件日志旧的接在前面;不丢旧数据")
    func mergesIntoExisting() throws {
        let (legacy, root) = dirs()
        try write(#"{"days":{"2026-10-20":{"sessions":5,"characters":53},"2026-10-27":{"sessions":2,"characters":54}}}"#,
                  legacy.appendingPathComponent("usage-stats.json"))
        try write(#"{"days":{"2026-10-27":{"sessions":1,"characters":10},"2026-10-30":{"sessions":3,"characters":30}}}"#,
                  root.appendingPathComponent("usage-stats.json"))
        try write("旧", legacy.appendingPathComponent("asr-corpus/01.txt"))
        try write("旧二", legacy.appendingPathComponent("asr-corpus/02.txt"))
        try write("新", root.appendingPathComponent("asr-corpus/01.txt"))
        try write("old\n", legacy.appendingPathComponent("events.jsonl"))
        try write("new\n", root.appendingPathComponent("events.jsonl"))

        DataHomeMigration.run(from: legacy, to: root)

        let merged = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("usage-stats.json"))) as? [String: Any]
        let days = merged?["days"] as? [String: [String: Int]]
        #expect(days?["2026-10-20"] == ["sessions": 5, "characters": 53])
        #expect(days?["2026-10-27"] == ["sessions": 3, "characters": 64])
        #expect(days?["2026-10-30"] == ["sessions": 3, "characters": 30])
        #expect(try read(root.appendingPathComponent("asr-corpus/01.txt")) == "新")
        #expect(try read(root.appendingPathComponent("asr-corpus/02.txt")) == "旧二")
        #expect(try read(root.appendingPathComponent("events.jsonl")) == "old\nnew\n")
        // 同名语料保留目标那份,旧的留在原处(不丢),旧目录因此保留
        #expect(try read(legacy.appendingPathComponent("asr-corpus/01.txt")) == "旧")
        #expect(!fm.fileExists(atPath: legacy.appendingPathComponent("usage-stats.json").path))
    }

    @Test("没有旧目录:只建 0700 的新目录;已存在的新目录权限收紧")
    func noLegacy() throws {
        let (legacy, root) = dirs()
        DataHomeMigration.run(from: legacy, to: root)
        #expect(try mode(root) == 0o700)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        DataHomeMigration.run(from: legacy, to: root)
        #expect(try mode(root) == 0o700)
    }

    @Test("旧目录里有不认识的文件:不动它,旧目录保留")
    func keepsUnknownFiles() throws {
        let (legacy, root) = dirs()
        try write("x", legacy.appendingPathComponent("unknown.bin"))
        try write("{}", legacy.appendingPathComponent("last-session.json"))
        DataHomeMigration.run(from: legacy, to: root)
        #expect(fm.fileExists(atPath: legacy.appendingPathComponent("unknown.bin").path))
        #expect(!fm.fileExists(atPath: legacy.appendingPathComponent("last-session.json").path))
    }

    @Test("用量统计合并读不出(坏文件):不覆盖,旧文件改名 .legacy 搬过去留底")
    func corruptUsageKeptAside() throws {
        let (legacy, root) = dirs()
        try write("{坏", legacy.appendingPathComponent("usage-stats.json"))
        try write(#"{"days":{}}"#, root.appendingPathComponent("usage-stats.json"))
        DataHomeMigration.run(from: legacy, to: root)
        #expect(try read(root.appendingPathComponent("usage-stats.json")) == #"{"days":{}}"#)
        #expect(try read(root.appendingPathComponent("usage-stats.legacy.json")) == "{坏")
    }
}
