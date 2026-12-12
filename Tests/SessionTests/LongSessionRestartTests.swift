import Foundation
import Testing
import AgentCore
@testable import Session

/// 重启拼账的正确性(ADR-0024 4.8):改写快路径不让链分叉;没有结果的调用怎么收口;同一次运行换过段的「未处理」。
@MainActor
@Suite("长期会话·重启拼账")
struct LongSessionRestartTests {
    private struct PassAll: GateKeeping {
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict { .pass }
    }

    /// 选区内容(第一次运行有选区、之后没有)。
    final class Selection: @unchecked Sendable {
        var text = ""
    }

    private static let call = ToolCall(id: "c1", name: "shell", args: [:])

    private static func makeFlow(_ model: LedgerScriptedModel, journal: SessionJournal, selection: Selection = Selection()) -> AgentFlow {
        AgentFlow(transcriber: LedgerSilentTranscriber(), model: model, tools: LedgerQuickTools(), sensors: LedgerQuietSensor(),
                  status: LedgerSilentPanel(), gate: PassAll(), selectedText: { selection.text },
                  journal: journal, modelName: "glm", feed: ChatFeed())
    }

    /// 账上 c1 的结果有几条、是否紧跟在发出 c1 的那条回复之后。
    private static func filler(in log: Conversation) -> (count: Int, adjacent: Bool) {
        let items = log.items
        let results = items.indices.filter { if case .toolResult("c1", _, _) = items[$0] { true } else { false } }
        let callIndex = items.firstIndex { if case .assistant(let m) = $0 { m.calls.contains(call) } else { false } }
        return (results.count, results.first.map { $0 == (callIndex ?? -2) + 1 } ?? false)
    }

    @Test("补「已取消」→ 开场走改写快路径成功 → 再开一轮 → 重启:补的结果只一条、紧跟调用,账与运行期逐条相同")
    func rewriteDoesNotForkChain() async throws {
        let journal = tempLedgerJournal("rewrite-fork")
        _ = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
            .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「跑一下」"), .append))),
            .ledger(LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "", calls: [Self.call])), .append))),
        ])
        let selection = Selection()
        selection.text = "原来的文字"
        let model = LedgerScriptedModel([AssistantMessage(text: "改好的文字"), AssistantMessage(text: "好")])
        let flow = Self.makeFlow(model, journal: journal, selection: selection)
        await flow.run(typed: "改短一点")
        selection.text = ""
        await flow.run(typed: "接着说")
        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        let log = try #require(restarted.lastLog)
        #expect(log == flow.lastLog)
        let filler = Self.filler(in: log)
        #expect(filler.count == 1 && filler.adjacent)
        #expect(log.entries.map(\.seq) == Array(1...log.entries.count))
    }

    @Test("调用后面已夹了别的条目:不补结果(补在账尾也不紧跟),改由替换把调用从模型视图里拿掉;再重启不重复")
    func nonAdjacentDanglingCallIsVoided() async throws {
        let journal = tempLedgerJournal("dangling-gap")
        _ = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
            .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「跑一下」"), .append))),
            .ledger(LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "我来跑", calls: [Self.call])), .append))),
            .ledger(LedgerEntry(seq: 3, kind: .item(.user("用户说:「后来的话」"), .append))),
        ])
        let restored = try #require(journal.restoreLedger())
        #expect(Self.filler(in: restored.conversation).count == 0)
        #expect(restored.conversation.compactedForModel() == [
            .user("用户说:「跑一下」"), .assistant(AssistantMessage(text: "我来跑")), .user("用户说:「后来的话」"),
        ])
        #expect(restored.unjournaledEntries.count == 1)
        #expect(restored.conversation.items.count == 3)  // 原样投影不变

        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = Self.makeFlow(model, journal: journal)
        await flow.run(typed: "接着说")
        #expect(model.requests.first?.items.contains { if case .assistant(let m) = $0 { !m.calls.isEmpty } else { false } } == false)
        let again = try #require(journal.restoreLedger())
        #expect(again.unjournaledEntries.isEmpty)
        #expect(again.conversation == flow.lastLog)
    }

    @Test("同一次运行压缩换过段:几段的旁注合在一起算「未处理」;别的运行的旁注不算")
    func unreadAcrossSameRunSegments() async throws {
        for sameRun in [true, false] {
            let journal = tempLedgerJournal("unread-segments")
            let first = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
                .inboxNote(.init(id: "x", slot: .steer, text: "用户说:「插话一」")),
                .inboxNote(.init(id: "y", slot: .steer, text: "用户说:「插话二」")),
                .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「开场」"), .append))),
            ])
            let tape = SessionTape(id: "20200101-100001-bbbbbb", journal: journal, now: Date.init)
            await tape.record(.sessionStart(.init(kind: .agent)))
            await tape.record(.continuation(.init(from: first, ledgerItems: 0, sameRun: sameRun)))
            await tape.record(.item(ItemRecord(item: .user("用户说:「插话二」"), inboxId: "y", ledgerSeq: 2)))
            let restored = try #require(journal.restoreLedger())
            #expect(restored.unreadInputs.map(\.id) == (sameRun ? ["x"] : []), "sameRun \(sameRun)")
        }
    }

    @Test("只读要用的段时,下界所在那段是同一次运行里压缩换出来的:接着读到这次运行的第一段,旁注照样算全")
    func partialLoadReadsWholeRunForUnread() async throws {
        let journal = tempLedgerJournal("unread-partial")
        let first = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
            .inboxNote(.init(id: "x", slot: .steer, text: "用户说:「插话」")),
            .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「开场」"), .append))),
        ])
        let tape = SessionTape(id: "20200101-100001-bbbbbb", journal: journal, now: Date.init)
        await tape.record(.sessionStart(.init(kind: .agent)))
        await tape.record(.continuation(.init(from: first, ledgerItems: 0, sameRun: true)))
        for entry in [
            LedgerEntry(seq: 2, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
            LedgerEntry(seq: 3, kind: .compactionSummary(CompactionSummary(covered: [1], model: "glm", draft: "稿"))),
            LedgerEntry(seq: 4, kind: .item(.user("〔检查点〕"), .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 1, summarySeq: 3))),
            LedgerEntry(seq: 5, kind: .compactionEnd(CompactionEnd(viewFloorSeq: 3))),
        ] { await tape.record(.ledger(entry)) }
        let load = try #require(journal.loadMainLedger())
        #expect(load.segments.map(\.id) == [first, tape.id])
        #expect(journal.restoreLedger(from: load).unreadInputs.map(\.id) == ["x"])
    }

    @Test("清理:最新一次运行压缩换过段、两段都满 30 天,第一段的条目已被盖住也留着,「未处理」的旁注照样在")
    func pruneKeepsWholeLatestRun() async throws {
        let journal = tempLedgerJournal("unread-prune")
        let first = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
            .inboxNote(.init(id: "x", slot: .steer, text: "用户说:「插话」")),
            .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「开场」"), .append))),
        ])
        let tape = SessionTape(id: "20200101-100001-bbbbbb", journal: journal, now: Date.init)
        await tape.record(.sessionStart(.init(kind: .agent)))
        await tape.record(.continuation(.init(from: first, ledgerItems: 0, sameRun: true)))
        for entry in [
            LedgerEntry(seq: 2, kind: .compactionStart(CompactionStart(reason: .stepBoundary))),
            LedgerEntry(seq: 3, kind: .compactionSummary(CompactionSummary(covered: [1], model: "glm", draft: "稿"))),
            LedgerEntry(seq: 4, kind: .item(.user("〔检查点〕"), .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 1, summarySeq: 3))),
            LedgerEntry(seq: 5, kind: .compactionEnd(CompactionEnd(viewFloorSeq: 3))),
        ] { await tape.record(.ledger(entry)) }
        for id in [first, tape.id] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
                                                  ofItemAtPath: journal.fileURL(for: id).path)
        }
        journal.prune(keepingDays: 30)
        #expect(FileManager.default.fileExists(atPath: journal.fileURL(for: first).path))
        #expect(try #require(journal.restoreLedger()).unreadInputs.map(\.id) == ["x"])
    }
}
