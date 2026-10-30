import Foundation
import Testing
import AgentCore
import Transcriber
@testable import Session

/// 会话记录(ADR-0020):一场一个 JSONL、原样逐条、截图另存、延续链回读、30 天清理。
@Suite("SessionJournal")
struct SessionJournalTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t: TimeInterval = Date().timeIntervalSince1970.rounded()  // 清理按真实修改时间比,时钟须贴近现在
        var now: Date { lock.withLock { Date(timeIntervalSince1970: t) } }
        func advance(_ s: TimeInterval) { lock.withLock { t += s } }
    }

    private func makeJournal(_ clock: Clock = Clock()) -> SessionJournal {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-journal-\(UUID().uuidString)")
        return SessionJournal(directory: dir, now: { clock.now })
    }

    private func lines(_ journal: SessionJournal, _ tape: SessionTape) throws -> [[String: Any]] {
        let text = try String(contentsOf: journal.fileURL(for: tape.id), encoding: .utf8)
        return try text.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private static let call = ToolCall(id: "c1", name: "open_app", args: ["name": "备忘录"])

    @Test("一行一条:公共字段 + type 平铺,seq 递增,各类型解码回原值")
    func roundTrip() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .agent, frontApp: "com.apple.Notes", model: "glm"))
        let entries: [JournalEntry] = [
            .utterance(.init(text: "打开备忘录", degraded: false,
                             segments: [TranscriptSegment(text: "打", start: 0, end: 0.2)], holdMs: 1200, finalizeMs: 300)),
            .continuation(.init(from: "20260101-000000-aaaaaa", seedItems: 4)),
            .item(.init(item: .user("用户说:「打开备忘录」"))),
            .item(.init(item: .observation(Observation(text: "│ [e1] button「新建」", capturedAt: 5)), ms: 80)),
            .item(.init(item: .assistant(AssistantMessage(text: "好", calls: [Self.call])), model: "glm", ms: 4200, firstTextMs: 900)),
            .gate(GateDecision(callID: "c1", tool: "open_app", ruleID: "r", reason: "确认?", outcome: .approved, waitMs: 700)),
            .item(.init(item: .toolResult(callID: "c1", name: "open_app", result: .success("已打开")), ms: 150)),
            .rewrite(.init(selection: "hello", instruction: "译成中文", output: "你好", ok: true)),
            .injection(.init(route: "ax", live: true, ok: true)),
            .sessionEnd(.init(outcome: .done, reason: nil, grantedRules: ["r"], totalMs: 9000)),
        ]
        for entry in entries { await tape.record(entry) }

        let decoded = try SessionJournal.readLines(journal.fileURL(for: tape.id))
        #expect(decoded.map(\.seq) == Array(0...entries.count))
        #expect(decoded.dropFirst().map(\.entry) == entries)
        #expect(decoded.allSatisfy { $0.sessionId == tape.id })

        let raw = try lines(journal, tape)
        #expect(raw.map { $0["type"] as? String } == [
            "session-start", "utterance", "continuation", "item", "item", "item", "gate", "item",
            "rewrite", "injection", "session-end",
        ])
        #expect(raw[0]["frontApp"] as? String == "com.apple.Notes")
        #expect(raw[3]["role"] as? String == "user")
        #expect(raw[5]["role"] as? String == "assistant" && raw[5]["ms"] as? Int == 4200)
        #expect((raw[0]["timestamp"] as? String)?.hasSuffix("Z") ?? false)
    }

    @Test("观察截图另存为 <id>/obs-<seq>.jpg,行内只记文件名、条目不带字节")
    func imageStoredBeside() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .agent))
        let bytes = Data([0xFF, 0xD8, 0x01])
        await tape.record(.item(.init(item: .observation(Observation(text: "屏幕", imageJPEG: bytes)))))

        let line = try #require(try SessionJournal.readLines(journal.fileURL(for: tape.id)).last)
        guard case .item(let record) = line.entry, case .observation(let obs) = record.item else {
            Issue.record("expected observation item"); return
        }
        #expect(obs.imageJPEG == nil)
        let name = try #require(record.image)
        #expect(name == "obs-1.jpg")
        let stored = journal.directory.appendingPathComponent(tape.id).appendingPathComponent(name)
        #expect(try Data(contentsOf: stored) == bytes)
    }

    @Test("延续链:取最新一场有条目的 Agent 会话,沿 continuation 往前拼;结束时刻与放行记忆取 session-end")
    func continuationChain() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let first = await journal.open(.init(kind: .agent))
        await first.record(.item(.init(item: .user("用户说:「一」"))))
        await first.record(.item(.init(item: .assistant(AssistantMessage(text: "好的一")))))
        await first.record(.sessionEnd(.init(outcome: .done, grantedRules: ["a"], totalMs: 1)))
        clock.advance(60)
        let second = await journal.open(.init(kind: .agent))
        await second.record(.continuation(.init(from: first.id, seedItems: 2)))
        await second.record(.item(.init(item: .user("用户说:「二」"))))
        await second.record(.sessionEnd(.init(outcome: .done, grantedRules: ["a", "b"], totalMs: 1)))
        let endedAt = clock.now.timeIntervalSince1970
        clock.advance(60)
        // 之后的听写、没有条目的 Agent 会话(改写快路径)都不算
        let dictation = await journal.open(.init(kind: .dictation))
        await dictation.record(.sessionEnd(.init(outcome: .done, totalMs: 1)))
        clock.advance(1)
        let rewrite = await journal.open(.init(kind: .agent))
        await rewrite.record(.rewrite(.init(selection: "x", instruction: "y", output: "z", ok: true)))

        let seed = try #require(journal.lastAgentChain(budget: 60))
        #expect(seed.sessionId == second.id)
        #expect(seed.conversation.items == [
            .user("用户说:「一」"), .assistant(AssistantMessage(text: "好的一")), .user("用户说:「二」"),
        ])
        #expect(seed.endedAt == endedAt)
        #expect(seed.grantedRuleIDs == ["a", "b"])
    }

    @Test("中途退出(无 session-end):结束时刻取最后一行,放行记忆为空")
    func crashedSession() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let tape = await journal.open(.init(kind: .agent))
        clock.advance(5)
        await tape.record(.item(.init(item: .user("用户说:「半截」"))))
        let seed = try #require(journal.lastAgentChain(budget: 60))
        #expect(seed.endedAt == clock.now.timeIntervalSince1970)
        #expect(seed.grantedRuleIDs.isEmpty)
    }

    @Test("坏行跳过,其余照读;没有记录时返回 nil")
    func corruptLineSkipped() async throws {
        let journal = makeJournal()
        #expect(journal.lastAgentChain(budget: 60) == nil)
        let tape = await journal.open(.init(kind: .agent))
        let handle = try FileHandle(forWritingTo: journal.fileURL(for: tape.id))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{不是 json\n".utf8))
        try handle.close()
        await tape.record(.item(.init(item: .user("用户说:「好行」"))))
        #expect(journal.lastAgentChain(budget: 60)?.conversation.items == [.user("用户说:「好行」")])
    }

    @Test("清理:修改时间早于保留期的记录与截图目录删除,新的保留")
    func prune() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let old = await journal.open(.init(kind: .agent))
        await old.record(.item(.init(item: .observation(Observation(text: "s", imageJPEG: Data([1]))))))
        let fresh = await journal.open(.init(kind: .dictation))
        let oldDate = clock.now.addingTimeInterval(-31 * 86_400)
        for url in [journal.fileURL(for: old.id), journal.directory.appendingPathComponent(old.id)] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        journal.prune(keepingDays: 30)
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: journal.fileURL(for: old.id).path))
        #expect(!fm.fileExists(atPath: journal.directory.appendingPathComponent(old.id).path))
        #expect(fm.fileExists(atPath: journal.fileURL(for: fresh.id).path))
    }

    @Test("会话 id:本地时间前缀,按文件名排序即时间序")
    func sortableIDs() async {
        let clock = Clock()
        let journal = makeJournal(clock)
        let a = await journal.open(.init(kind: .agent))
        clock.advance(1)
        let b = await journal.open(.init(kind: .agent))
        #expect(a.id < b.id)
        #expect(a.id.range(of: #"^\d{8}-\d{6}-[0-9a-f]{6}$"#, options: .regularExpression) != nil)
    }
}
