import Foundation
import Testing
import AgentCore
import Transcriber
@testable import Session

/// 会话记录(ADR-0020):一场一个 JSONL、原样逐条、截图另存、延续链回读、30 天清理。
@Suite("SessionJournal", .timeLimit(.minutes(1)))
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
            .continuation(.init(from: "20260101-000000-aaaaaa", ledgerItems: 4)),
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

    @Test("写入排队计时:排队慢的行带三个时刻、读回原样;不慢的行与没给的不带;计时坏了不连累整行")
    func writeTiming() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let tape = await journal.open(.init(kind: .agent, frontApp: "com.apple.Notes", model: "glm"))
        let now = clock.now
        let slow = WriteTiming(queued: now.addingTimeInterval(-2), started: now.addingTimeInterval(-1.5),
                               previousDone: now.addingTimeInterval(-1))
        await tape.record(.item(.init(item: .user("慢的那行"))), timing: slow)
        await tape.record(.item(.init(item: .user("快的那行"))),
                          timing: WriteTiming(queued: now.addingTimeInterval(-0.01), started: now, previousDone: nil))
        await tape.record(.item(.init(item: .user("没计时的那行"))))

        let decoded = try SessionJournal.readLines(journal.fileURL(for: tape.id))
        #expect(decoded.map(\.seq) == [0, 1, 2, 3])
        #expect(decoded[1].timing == slow)
        #expect(decoded[0].timing == nil)  // 开场行
        #expect(decoded[2].timing == nil)
        #expect(decoded[3].timing == nil)
        let raw = try lines(journal, tape)
        #expect((raw[1]["timing"] as? [String: Any])?.count == 3)
        #expect(raw[2]["timing"] == nil)

        // 计时读不出:整行照读,计时当没有(坏行会被跳过,账上少一行,诊断信息不能连累它)
        let url = journal.fileURL(for: tape.id)
        let text = try String(contentsOf: url, encoding: .utf8)
        try text.replacingOccurrences(of: "\"queued\":\"", with: "\"queued\":\"不是时间")
            .write(to: url, atomically: true, encoding: .utf8)
        let reread = try SessionJournal.readLines(url)
        #expect(reread.map(\.seq) == [0, 1, 2, 3])
        #expect(reread[1].entry == decoded[1].entry)
        #expect(reread[1].timing == nil)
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
        await second.record(.continuation(.init(from: first.id, ledgerItems: 2)))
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

        let seed = try #require(journal.restoreLedger())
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
        let seed = try #require(journal.restoreLedger())
        #expect(seed.endedAt == clock.now.timeIntervalSince1970)
        #expect(seed.grantedRuleIDs.isEmpty)
    }

    @Test("坏行跳过,其余照读;没有记录时返回 nil")
    func corruptLineSkipped() async throws {
        let journal = makeJournal()
        #expect(journal.restoreLedger() == nil)
        let tape = await journal.open(.init(kind: .agent))
        let handle = try FileHandle(forWritingTo: journal.fileURL(for: tape.id))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{不是 json\n".utf8))
        try handle.close()
        await tape.record(.item(.init(item: .user("用户说:「好行」"))))
        #expect(journal.restoreLedger()?.conversation.items == [.user("用户说:「好行」")])
    }

    @Test("清理:修改时间早于保留期的记录与截图目录删除,新的保留")
    func prune() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        // 听写记录按 30 天清;主 Agent 链上的段另有条件(最新一段永远留,见 SessionJournalSegmentTests)
        let old = await journal.open(.init(kind: .dictation))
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

    @Test("会话 id:UTC 时间前缀,按文件名排序即时间序(不受夏令时与改时区影响)")
    func sortableIDs() async {
        let clock = Clock()
        let journal = makeJournal(clock)
        let a = await journal.open(.init(kind: .agent))
        clock.advance(1)
        let b = await journal.open(.init(kind: .agent))
        #expect(a.id < b.id)
        #expect(a.id.range(of: #"^\d{8}-\d{6}-[0-9a-f]{6}$"#, options: .regularExpression) != nil)
    }

    @Test("中途退出卡在工具调用与结果之间:恢复时补配对「已取消:会话中途退出」,模型不会因孤立调用拒收")
    func danglingCallsPaired() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let first = await journal.open(.init(kind: .agent))
        await first.record(.item(.init(item: .user("用户说:「一」"))))
        await first.record(.item(.init(item: .assistant(AssistantMessage(text: "", calls: [Self.call])))))
        clock.advance(1)
        let second = await journal.open(.init(kind: .agent))
        await second.record(.continuation(.init(from: first.id, ledgerItems: 2)))
        await second.record(.item(.init(item: .user("用户说:「二」"))))
        await second.record(.sessionEnd(.init(outcome: .done, totalMs: 1)))

        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation.items == [
            .user("用户说:「一」"),
            .assistant(AssistantMessage(text: "", calls: [Self.call])),
            .toolResult(callID: "c1", name: "open_app", result: .failure("已取消:会话中途退出")),
            .user("用户说:「二」"),
        ])
    }

    @Test("出错收尾(failed)但有日志条目的会话照样当延续起点,与运行期一致(出错也记下已入账的部分);没读的照常带出")
    func failedSessionStillSeeds() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let good = await journal.open(.init(kind: .agent))
        await good.record(.item(.init(item: .user("用户说:「好」"))))
        await good.record(.sessionEnd(.init(outcome: .done, totalMs: 1)))
        clock.advance(1)
        let bad = await journal.open(.init(kind: .agent))
        await bad.record(.item(.init(item: .user("用户说:「坏」"))))
        await bad.record(.inboxNote(.init(id: "e1", slot: .steer, text: "用户说:「没读到」", source: .voice)))
        await bad.record(.sessionEnd(.init(outcome: .failed, reason: "大脑出错", totalMs: 1)))
        clock.advance(1)
        let empty = await journal.open(.init(kind: .agent))  // 开麦失败:没有条目,照旧跳过
        await empty.record(.sessionEnd(.init(outcome: .failed, reason: "启动失败", totalMs: 1)))

        let seed = try #require(journal.restoreLedger())
        #expect(seed.sessionId == bad.id)
        #expect(seed.conversation.items == [.user("用户说:「坏」")])
        #expect(seed.unreadInputs.map(\.id) == ["e1"])
        #expect(seed.unreadInputs.first?.source == .voice)
    }

    @Test("收件旁注:写出读回原样;旧记录没有 source 按打字算;旧的条目行没有 inboxId 照常解码")
    func inboxNoteRoundTrip() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .agent))
        let note = JournalEntry.InboxNote(id: "e1", slot: .followUp, text: "用户说:「排着」", source: .voice)
        await tape.record(.inboxNote(note))
        await tape.record(.item(ItemRecord(item: .user("用户说:「排着」"), inboxId: "e1")))
        let read = try SessionJournal.readLines(journal.fileURL(for: tape.id)).map(\.entry)
        #expect(read == [.sessionStart(.init(kind: .agent)), .inboxNote(note),
                         .item(ItemRecord(item: .user("用户说:「排着」"), inboxId: "e1"))])

        let decoder = JSONDecoder()
        let oldNote = #"{"sessionId":"s","seq":1,"timestamp":"2026-12-12T00:00:00.000Z","type":"inbox-note","id":"x","slot":"steer","text":"t"}"#
        let decodedNote = try decoder.decode(JournalLine.self, from: Data(oldNote.utf8))
        #expect(decodedNote.entry == .inboxNote(.init(id: "x", slot: .steer, text: "t", source: .text)))
        let oldItem = #"{"sessionId":"s","seq":2,"timestamp":"2026-12-12T00:00:00.000Z","type":"item","role":"user","text":"用户说:「旧」"}"#
        let decodedItem = try decoder.decode(JournalLine.self, from: Data(oldItem.utf8))
        guard case .item(let record) = decodedItem.entry else { Issue.record("应是条目行"); return }
        #expect(record.inboxId == nil)
        #expect(record.item == .user("用户说:「旧」"))
    }

    @Test("同一事件两条旁注(挪格等)只算一条未读;被读走的不算")
    func duplicateNotesCountOnce() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .agent))
        await tape.record(.item(.init(item: .user("用户说:「开场」"))))
        await tape.record(.inboxNote(.init(id: "e1", slot: .steer, text: "用户说:「一」")))
        await tape.record(.inboxNote(.init(id: "e1", slot: .followUp, text: "用户说:「一」")))
        await tape.record(.inboxNote(.init(id: "e2", slot: .steer, text: "用户说:「二」")))
        await tape.record(.item(ItemRecord(item: .user("用户说:「二」"), inboxId: "e2")))
        let seed = try #require(journal.restoreLedger())
        #expect(seed.unreadInputs.map(\.id) == ["e1"])
    }

    @Test("整条链拼回,不再按条数截断")
    func chainReadsWhole() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let a = await journal.open(.init(kind: .agent))
        await a.record(.item(.init(item: .user("用户说:「a」"))))
        clock.advance(1)
        let b = await journal.open(.init(kind: .agent))
        await b.record(.continuation(.init(from: a.id, ledgerItems: 1)))
        await b.record(.item(.init(item: .user("用户说:「b1」"))))
        await b.record(.item(.init(item: .user("用户说:「b2」"))))
        #expect(journal.restoreLedger()?.conversation.items == [.user("用户说:「a」"), .user("用户说:「b1」"), .user("用户说:「b2」")])
    }

    @Test("目录 0700:记录含原话与屏幕内容,本机其他账户不可读")
    func privateDirectories() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .agent))
        await tape.record(.item(.init(item: .observation(Observation(text: "s", imageJPEG: Data([1]))))))
        for url in [journal.directory, journal.directory.appendingPathComponent(tape.id)] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
        }
        let fileMode = try FileManager.default.attributesOfItem(atPath: journal.fileURL(for: tape.id).path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
    }

    @Test("工具结果带的截图(look)同样另存,行内只记文件名")
    func toolImageStoredBeside() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .agent))
        let shot = ToolResult(ok: true, detail: "看到了", image: Data([7, 7]))
        await tape.record(.item(.init(item: .toolResult(callID: "c", name: "look", result: shot))))
        let line = try #require(try SessionJournal.readLines(journal.fileURL(for: tape.id)).last)
        guard case .item(let record) = line.entry, case .toolResult(_, _, let result) = record.item else {
            Issue.record("expected tool result"); return
        }
        #expect(result.image == nil && result.detail == "看到了")
        #expect(record.image == "tool-1.jpg")
        let stored = journal.directory.appendingPathComponent(tape.id).appendingPathComponent("tool-1.jpg")
        #expect(try Data(contentsOf: stored) == Data([7, 7]))
    }

    @Test("终稿带录音:存成 <id>/utterance-<seq>.wav(16-bit 单声道,0600),行内只记文件名")
    func utteranceAudioStoredAsWav() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .dictation))
        let samples: [Float] = [0, 0.5, -0.5, 1.5]
        await tape.record(.utterance(.init(text: "你好", degraded: false)), audio: RecordedAudio(samples: samples, sampleRate: 16_000))
        let line = try #require(try SessionJournal.readLines(journal.fileURL(for: tape.id)).last)
        guard case .utterance(let said) = line.entry else { Issue.record("expected utterance"); return }
        let name = try #require(said.audio)
        #expect(name == "utterance-1.wav")
        let url = journal.directory.appendingPathComponent(tape.id).appendingPathComponent(name)
        let wav = try Data(contentsOf: url)
        #expect(wav.count == 44 + samples.count * 2)
        #expect(wav.prefix(4) == Data("RIFF".utf8) && wav[8..<12] == Data("WAVE".utf8))
        #expect(wav.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == 16_000)
        #expect(wav.subdata(in: 50..<52).withUnsafeBytes { $0.loadUnaligned(as: Int16.self) } == Int16.max)  // 1.5 截到 1
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test("没有录音或录音为空:不写文件,audio 为空")
    func noAudioNoFile() async throws {
        let journal = makeJournal()
        let tape = await journal.open(.init(kind: .dictation))
        await tape.record(.utterance(.init(text: "", degraded: false)), audio: RecordedAudio(samples: [], sampleRate: 16_000))
        let line = try #require(try SessionJournal.readLines(journal.fileURL(for: tape.id)).last)
        if case .utterance(let said) = line.entry { #expect(said.audio == nil) }
    }

    @Test("录音单独只留 7 天:旧录音删、截图和记录照留;删录音不推迟整场 30 天清理(目录年龄看记录文件)")
    func audioPrunedAfterSevenDays() async throws {
        let clock = Clock()
        let journal = makeJournal(clock)
        let tape = await journal.open(.init(kind: .dictation))
        await tape.record(.utterance(.init(text: "你好", degraded: false)), audio: RecordedAudio(samples: [0.1], sampleRate: 16_000))
        await tape.record(.item(.init(item: .observation(Observation(text: "s", imageJPEG: Data([1]))))))
        let fm = FileManager.default
        let dir = journal.directory.appendingPathComponent(tape.id)
        await tape.record(.utterance(.init(text: "新的", degraded: false)), audio: RecordedAudio(samples: [0.2], sampleRate: 16_000))
        let wav = dir.appendingPathComponent("utterance-1.wav"), jpg = dir.appendingPathComponent("obs-2.jpg")
        let recent = dir.appendingPathComponent("utterance-3.wav")
        let eightDaysAgo = clock.now.addingTimeInterval(-8 * 86_400)
        for url in [wav, jpg, dir, journal.fileURL(for: tape.id)] {
            try fm.setAttributes([.modificationDate: eightDaysAgo], ofItemAtPath: url.path)
        }
        try fm.setAttributes([.modificationDate: clock.now.addingTimeInterval(-6 * 86_400)], ofItemAtPath: recent.path)
        journal.prune(keepingDays: 30, audioKeepingDays: 7)
        #expect(!fm.fileExists(atPath: wav.path))
        #expect(fm.fileExists(atPath: recent.path))  // 6 天前的录音还在
        #expect(fm.fileExists(atPath: jpg.path))
        #expect(fm.fileExists(atPath: journal.fileURL(for: tape.id).path))

        // 再过 23 天:记录满 31 天,目录(虽因删录音被刷新了修改时间)随记录一起删
        let thirtyOneDaysAgo = clock.now.addingTimeInterval(-31 * 86_400)
        try fm.setAttributes([.modificationDate: thirtyOneDaysAgo], ofItemAtPath: journal.fileURL(for: tape.id).path)
        journal.prune(keepingDays: 30, audioKeepingDays: 7)
        #expect(!fm.fileExists(atPath: dir.path))
        #expect(!fm.fileExists(atPath: journal.fileURL(for: tape.id).path))
    }

    @Test("会话目录不进 Time Machine 备份")
    func excludedFromBackup() throws {
        let journal = makeJournal()
        journal.excludeFromBackup()
        let values = try journal.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }
}
