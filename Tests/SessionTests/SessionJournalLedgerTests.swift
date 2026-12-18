import Foundation
import Testing
import AgentCore
@testable import Session

/// 会话记录落账序号、重启按账序号原样重建(ADR-0024 4.8;修订 ADR-0020 第 3 条)。
@Suite("会话记录·账落盘与重建", .timeLimit(.minutes(1)))
struct SessionJournalLedgerTests {
    private static func user(_ text: String) -> ConversationItem { .user("用户说:「\(text)」") }

    /// 六条普通条目 + 一次压缩的四条(检查点盖 #1–#4)。
    private static let base: [LedgerEntry] = [
        LedgerEntry(seq: 1, kind: .item(user("一"), .append)),
        LedgerEntry(seq: 2, kind: .item(.observation(Observation(text: "屏幕")), .append)),
        LedgerEntry(seq: 3, kind: .request(RequestConfig(system: "sys", tools: [], model: "glm"))),
        LedgerEntry(seq: 4, kind: .item(.assistant(AssistantMessage(text: "好")), .append),
                    requestStamp: RequestStamp(requestSeq: 3, sentSeqs: [1, 2], runtimeContext: "<vela:ctx>a</vela:ctx>")),
        LedgerEntry(seq: 5, kind: .item(user("二"), .append)),
        LedgerEntry(seq: 6, kind: .item(.assistant(AssistantMessage(text: "嗯")), .append)),
    ]
    private static let compaction: [LedgerEntry] = [
        LedgerEntry(seq: 7, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
        LedgerEntry(seq: 8, kind: .compactionSummary(CompactionSummary(covered: [1, 2, 4], tokensBefore: 40, model: "glm", draft: "稿"))),
        LedgerEntry(seq: 9, kind: .item(.user("〔检查点〕"), .replace(firstSeq: 1, lastSeq: 4, anchorSeq: 1, summarySeq: 8))),
        LedgerEntry(seq: 10, kind: .compactionEnd(CompactionEnd())),
    ]

    @Test("各类账条目落盘回读:按账序号原样重建,与原账逐条相同")
    func roundTripsEveryKind() async throws {
        let journal = tempLedgerJournal()
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", (Self.base + Self.compaction).map(JournalEntry.ledger))
        let whole = try Conversation(entries: Self.base + Self.compaction)
        #expect(journal.readWholeLedger() == whole)
        // 内存里的账只留模型视图要用的那段:视图逐条相同
        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation == MainAgentRunner.memoryLedger(whole))
        #expect(seed.conversation.compactedForModel() == whole.compactedForModel())
        #expect(seed.unjournaledEntries.isEmpty)
    }

    @Test("崩溃落在四条压缩记录的任意位置(含写了半截的末行):重启后接着用,没被盖住的条目一条不少")
    func crashAnywhereInCompaction() async throws {
        for written in 0...Self.compaction.count {
            for halfLine in [false, true] {
                let journal = tempLedgerJournal("crash")
                let kept = Self.base + Self.compaction.prefix(written)
                let id = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", kept.map(JournalEntry.ledger))
                if halfLine { try appendRaw(#"{"sessionId":"x","seq":99,"type":"compaction-"#, to: journal.fileURL(for: id)) }
                var log = try #require(journal.readWholeLedger())
                #expect(try #require(journal.restoreLedger()).conversation.compactedForModel() == log.compactedForModel())
                #expect(log.entries.map(\.seq) == kept.map(\.seq), "写了 \(written) 条")
                #expect(log.foldIssues.isEmpty)
                let checkpointLanded = written >= 3
                let view = log.compactedForModel()
                if checkpointLanded {
                    #expect(view == [.user("〔检查点〕"), Self.user("二"), .assistant(AssistantMessage(text: "嗯"))])
                } else {
                    #expect(view == Self.base.compactMap(\.item))
                }
                // 接着用:新条目接在账尾,序号不撞;还能再压一次(锁不挡路)
                let next = log.append(Self.user("三"))
                #expect(next == (kept.last?.seq ?? 0) + 1)
                let viewSeqs = log.modelViewSeqs
                try log.appendReplacement(.user("〔新检查点〕"), covering: Array(viewSeqs.dropLast()))
                #expect(log.compactedForModel() == [.user("〔新检查点〕"), Self.user("三")])
                #expect(log.items == Self.base.compactMap(\.item) + [Self.user("三")])  // 原样投影一条不少
            }
        }
    }

    @Test("旧格式记录接在新格式之前:按首个账序号往回倒数编号;旧文件清掉一部分也不错位")
    func legacyNumberedBackward() async throws {
        let journal = tempLedgerJournal("legacy")
        let a = await writeAgentSession(journal, id: "20261201-100000-aaaaaa", [.item(.init(item: Self.user("a1")))])
        let b = await writeAgentSession(journal, id: "20261201-100100-bbbbbb", continues: a,
                                        [.item(.init(item: Self.user("b1"))), .item(.init(item: Self.user("b2")))])
        _ = await writeAgentSession(journal, id: "20261213-100000-cccccc", continues: b, [
            .ledger(LedgerEntry(seq: 4, kind: .item(Self.user("c4"), .append))),
            .ledger(LedgerEntry(seq: 5, kind: .item(Self.user("c5"), .append))),
        ])
        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation.entries.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(seed.conversation.items == ["a1", "b1", "b2", "c4", "c5"].map(Self.user))
        try FileManager.default.removeItem(at: journal.fileURL(for: a))
        let pruned = try #require(journal.restoreLedger())
        #expect(pruned.conversation.entries.map(\.seq) == [2, 3, 4, 5])
        #expect(pruned.conversation.items == ["b1", "b2", "c4", "c5"].map(Self.user))
    }

    @Test("旧格式倒数编号到小于 1(记录对不上):只留编得上号的最近几条,序号从 1 起")
    func legacyNumberingBelowOneFallsBack() async throws {
        let journal = tempLedgerJournal("legacy-low")
        let a = await writeAgentSession(journal, id: "20261201-100000-aaaaaa",
                                        ["a1", "a2", "a3"].map { .item(.init(item: Self.user($0))) })
        _ = await writeAgentSession(journal, id: "20261213-100000-cccccc", continues: a, [
            .ledger(LedgerEntry(seq: 2, kind: .item(Self.user("c2"), .append))),
        ])
        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation.entries.map(\.seq) == [1, 2])
        #expect(seed.conversation.items == ["a3", "c2"].map(Self.user))
    }

    @Test("倒数兜底截掉之后不以工具结果开头:调用被截掉的那条结果一并丢弃")
    func legacyFallbackDropsOrphanResult() async throws {
        let journal = tempLedgerJournal("legacy-orphan")
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        let a = await writeAgentSession(journal, id: "20261201-100000-aaaaaa", [
            .item(.init(item: Self.user("a1"))), .item(.init(item: .assistant(AssistantMessage(text: "", calls: [call])))),
            .item(.init(item: .toolResult(callID: "c1", name: "shell", result: .success("ok")))),
        ])
        _ = await writeAgentSession(journal, id: "20261213-100000-cccccc", continues: a, [
            .ledger(LedgerEntry(seq: 2, kind: .item(Self.user("c2"), .append))),
        ])
        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation.items == [Self.user("c2")])
    }

    @Test("整条链都是旧格式:从 1 编起,每场各补「已取消」配对,与升级前读法一致")
    func legacyOnlyChain() async throws {
        let journal = tempLedgerJournal("legacy-only")
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        _ = await writeAgentSession(journal, id: "20261201-100000-aaaaaa", [
            .item(.init(item: Self.user("a1"))), .item(.init(item: .assistant(AssistantMessage(text: "", calls: [call])))),
        ])
        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation.entries.map(\.seq) == [1, 2, 3])
        #expect(seed.unjournaledEntries.isEmpty)  // 旧格式的配对在读的时候补,不另记
    }

    @Test("同一秒里开的两场排不出先后:取账序号大的那场当最新")
    func sameSecondTieBrokenByLedgerSeq() async throws {
        let journal = tempLedgerJournal("tie")
        let older = await writeAgentSession(journal, id: "20261213-100000-ffffff", [
            .ledger(LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append))),
        ])
        _ = await writeAgentSession(journal, id: "20261213-100000-000000", continues: older, [
            .ledger(LedgerEntry(seq: 2, kind: .item(Self.user("二"), .append))),
        ])
        let seed = try #require(journal.restoreLedger())
        #expect(seed.sessionId == "20261213-100000-000000")
        #expect(seed.conversation.items == ["一", "二"].map(Self.user))
    }

    @Test("账序号不严格递增的坏行丢弃,其余照常")
    func outOfOrderLinesDropped() async throws {
        let journal = tempLedgerJournal("order")
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", [
            .ledger(LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append))),
            .ledger(LedgerEntry(seq: 2, kind: .item(Self.user("二"), .append))),
            .ledger(LedgerEntry(seq: 2, kind: .item(Self.user("重号"), .append))),
            .ledger(LedgerEntry(seq: 3, kind: .item(Self.user("三"), .append))),
        ])
        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation.items == ["一", "二", "三"].map(Self.user))
    }

    @Test("中途退出卡在工具调用与结果之间:重建时在账尾补「已取消」,交给下一次运行补记")
    func danglingCallFilledAtTail() async throws {
        let journal = tempLedgerJournal("dangling")
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", [
            .ledger(LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append))),
            .ledger(LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "", calls: [call])), .append))),
        ])
        let seed = try #require(journal.restoreLedger())
        let filler = LedgerEntry(seq: 3, kind: .item(.toolResult(callID: "c1", name: "shell", result: .failure("已取消:会话中途退出")), .append))
        #expect(seed.unjournaledEntries == [filler])
        #expect(seed.conversation.entries.last == filler)
    }

    @Test("调用 id 与视图下界之前的旧调用相同(固定 call_0)、中途退出卡在新调用上:按位置判,照样补「已取消」")
    func danglingCallSameIDAsOldOne() async throws {
        let journal = tempLedgerJournal("dangling-same-id")
        let call = ToolCall(id: "call_0", name: "shell", args: [:])
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", [
            LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append)),
            LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "", calls: [call])), .append)),
            LedgerEntry(seq: 3, kind: .item(.toolResult(callID: "call_0", name: "shell", result: .success("旧的")), .append)),
            LedgerEntry(seq: 4, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
            LedgerEntry(seq: 5, kind: .compactionSummary(CompactionSummary(covered: [1, 2, 3], model: "glm", draft: "稿"))),
            LedgerEntry(seq: 6, kind: .item(.user("〔检查点〕"), .replace(firstSeq: 1, lastSeq: 3, anchorSeq: 1, summarySeq: 5))),
            LedgerEntry(seq: 7, kind: .compactionEnd(CompactionEnd(viewFloorSeq: 5))),
            LedgerEntry(seq: 8, kind: .item(Self.user("再来"), .append)),
            LedgerEntry(seq: 9, kind: .item(.assistant(AssistantMessage(text: "", calls: [call])), .append)),
        ].map(JournalEntry.ledger))
        let seed = try #require(journal.restoreLedger())
        let filler = ConversationItem.toolResult(callID: "call_0", name: "shell", result: .failure("已取消:会话中途退出"))
        #expect(seed.unjournaledEntries.map(\.item) == [filler])
        // 模型视图不以没有结果的调用结尾
        #expect(seed.conversation.compactedForModel().last == filler)
    }

    @Test("没有结果的调用所在的回复已被检查点盖住:不补结果(补了反倒在视图里留下孤立的结果)")
    func danglingCallUnderCheckpointLeftAlone() async throws {
        let journal = tempLedgerJournal("dangling-covered")
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", [
            LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append)),
            LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "", calls: [call])), .append)),
            LedgerEntry(seq: 3, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
            LedgerEntry(seq: 4, kind: .compactionSummary(CompactionSummary(covered: [1, 2], model: "glm", draft: "稿"))),
            LedgerEntry(seq: 5, kind: .item(.user("〔检查点〕"), .replace(firstSeq: 1, lastSeq: 2, anchorSeq: 1, summarySeq: 4))),
            LedgerEntry(seq: 6, kind: .compactionEnd(CompactionEnd(viewFloorSeq: 4))),
        ].map(JournalEntry.ledger))
        let seed = try #require(journal.restoreLedger())
        #expect(seed.unjournaledEntries.isEmpty)
        #expect(seed.conversation.compactedForModel() == [.user("〔检查点〕")])
        #expect(seed.conversation.foldIssues.isEmpty)
    }

    /// 把记录文件第 `index` 行(从 0 数,第 0 行是开场)换成坏行
    private func corruptLine(_ index: Int, in url: URL) throws {
        var lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
        lines[index] = "{\"broken"
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    @Test("回复那行坏了、后面的工具结果还在:孤立的结果追加替换盖掉(原样投影不变),交给下一次运行补记")
    func orphanResultCovered() async throws {
        let journal = tempLedgerJournal("orphan-result")
        let call = ToolCall(id: "c1", name: "shell", args: [:])
        let id = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", [
            LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append)),
            LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "", calls: [call])), .append)),
            LedgerEntry(seq: 3, kind: .item(.toolResult(callID: "c1", name: "shell", result: .success("好了")), .append)),
            LedgerEntry(seq: 4, kind: .item(Self.user("二"), .append)),
        ].map(JournalEntry.ledger))
        try corruptLine(2, in: journal.fileURL(for: id))
        let seed = try #require(journal.restoreLedger())
        let note = ConversationItem.user("〔这里的一条工具结果找不到对应的调用(记录损坏),已作废〕")
        #expect(seed.unjournaledEntries.map(\.item) == [note])
        #expect(seed.conversation.compactedForModel() == [Self.user("一"), note, Self.user("二")])
        #expect(seed.conversation.items.contains(.toolResult(callID: "c1", name: "shell", result: .success("好了"))))
        #expect(seed.conversation.foldIssues.isEmpty)
    }

    @Test("孤立的结果夹在一串里:它之后的结果一并盖掉,回复上没拿到结果的调用拿掉")
    func orphanInsideRun() async throws {
        let journal = tempLedgerJournal("orphan-run")
        let calls = [ToolCall(id: "c1", name: "shell", args: [:]), ToolCall(id: "c2", name: "look", args: [:])]
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", [
            LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append)),
            LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "看看", calls: calls)), .append)),
            LedgerEntry(seq: 3, kind: .item(.toolResult(callID: "c1", name: "shell", result: .success("1")), .append)),
            LedgerEntry(seq: 4, kind: .item(.toolResult(callID: "c9", name: "shell", result: .success("分叉")), .append)),
            LedgerEntry(seq: 5, kind: .item(.toolResult(callID: "c2", name: "look", result: .success("2")), .append)),
            LedgerEntry(seq: 6, kind: .item(Self.user("二"), .append)),
        ].map(JournalEntry.ledger))
        let seed = try #require(journal.restoreLedger())
        let note = ConversationItem.user("〔这里的一条工具结果找不到对应的调用(记录损坏),已作废〕")
        #expect(seed.conversation.compactedForModel() == [
            Self.user("一"), .assistant(AssistantMessage(text: "看看", calls: [calls[0]])),
            .toolResult(callID: "c1", name: "shell", result: .success("1")), note, note, Self.user("二"),
        ])
        #expect(seed.conversation.foldIssues.isEmpty)
    }

    @Test("孤立的结果跟在没有调用、或调用都拿到了结果的回复后面:只盖结果,不给回复追加多余的替换", arguments: [
        [ToolCall](),
        [ToolCall(id: "c1", name: "shell", args: [:])],
    ])
    func orphanAfterSettledReply(_ calls: [ToolCall]) async throws {
        let journal = tempLedgerJournal("orphan-settled-\(calls.count)")
        let reply = ConversationItem.assistant(AssistantMessage(text: "好", calls: calls))
        let answers = calls.map { ConversationItem.toolResult(callID: $0.id, name: $0.name, result: .success("1")) }
        let items = [Self.user("一"), reply] + answers
            + [.toolResult(callID: "c9", name: "shell", result: .success("分叉")), Self.user("二")]
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", items.enumerated().map {
            JournalEntry.ledger(LedgerEntry(seq: $0.offset + 1, kind: .item($0.element, .append)))
        })
        let seed = try #require(journal.restoreLedger())
        let note = ConversationItem.user("〔这里的一条工具结果找不到对应的调用(记录损坏),已作废〕")
        #expect(seed.unjournaledEntries.map(\.item) == [note])
        #expect(seed.conversation.compactedForModel() == [Self.user("一"), reply] + answers + [note, Self.user("二")])
        #expect(seed.conversation.foldIssues.isEmpty)
    }

    @Test("中途退出卡在调用上、紧跟的结果里有不属于这条回复的:不补「已取消」,走替换拿掉没结果的调用、盖掉孤立的结果")
    func danglingWithForeignResult() async throws {
        let journal = tempLedgerJournal("dangling-foreign")
        let calls = [ToolCall(id: "c1", name: "shell", args: [:]), ToolCall(id: "c2", name: "look", args: [:])]
        _ = await writeAgentSession(journal, id: "20261213-100000-aaaaaa", [
            LedgerEntry(seq: 1, kind: .item(Self.user("一"), .append)),
            LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "看看", calls: calls)), .append)),
            LedgerEntry(seq: 3, kind: .item(.toolResult(callID: "c1", name: "shell", result: .success("1")), .append)),
            LedgerEntry(seq: 4, kind: .item(.toolResult(callID: "c9", name: "shell", result: .success("分叉")), .append)),
        ].map(JournalEntry.ledger))
        let seed = try #require(journal.restoreLedger())
        let note = ConversationItem.user("〔这里的一条工具结果找不到对应的调用(记录损坏),已作废〕")
        let trimmed = ConversationItem.assistant(AssistantMessage(text: "看看", calls: [calls[0]]))
        #expect(seed.unjournaledEntries.map(\.item) == [trimmed, note])
        #expect(seed.conversation.compactedForModel() == [
            Self.user("一"), trimmed, .toolResult(callID: "c1", name: "shell", result: .success("1")), note,
        ])
        #expect(seed.conversation.foldIssues.isEmpty)
    }

    private func appendRaw(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}
