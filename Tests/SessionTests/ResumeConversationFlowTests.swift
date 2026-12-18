import Foundation
import Testing
@testable import AgentCore
@testable import Session

/// 切回旧对话(/resume,ADR-0032)的次序与多本账:占位后来的输入接在切回那本;连续切回、切回后重新开始;
/// 旧前缀去重;候选按本记下只读变了的;切回只读一遍旧账(两种读法拼出的账相同)
@MainActor
@Suite("切回旧对话·次序与多本账", .timeLimit(.minutes(1)))
struct ResumeConversationFlowTests {
    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    /// 旧的事 → 重新开始 → 新的事
    private func twoBooks(_ journal: SessionJournal, model: LedgerScriptedModel = LedgerScriptedModel([AssistantMessage(text: "好")]),
                          feed: ChatFeed = ChatFeed()) async -> MainAgentRunner {
        let flow = makeMainRunner(model, journal: journal, feed: feed)
        await flow.run(typed: "旧的事")
        _ = await flow.startOver()
        await flow.run(typed: "新的事")
        return flow
    }

    private func restarted(_ journal: SessionJournal) -> MainAgentRunner {
        makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
    }

    @Test("切回占好位后来的输入:排在切回后面、接着切回的那本做;重启拼回的账里有它(同秒写的切回段不当成更新的那本)")
    func inputAfterClaimLandsInResumedBook() async throws {
        let journal = tempLedgerJournal("resume-order")
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let feed = ChatFeed()
        let flow = await twoBooks(journal, model: model, feed: feed)
        let target = try #require(await flow.resumableConversations().first)
        var claimed = false
        flow.onResumeClaimed = {
            // 切回已占位、排进运行链、还没做完:同一段主线程同步代码里送进输入(不靠轮询碰时机)
            claimed = flow.resumePending
            flow.receive(.person(id: "typed:接着说", source: .text, transcript: "接着说"))
        }
        #expect(await flow.resume(target.id) == .done)
        flow.onResumeClaimed = nil
        #expect(claimed)
        await flow.settle()
        let items = try #require(flow.lastLog?.items)
        #expect(items.first == typedEntry("旧的事"))
        #expect(items.contains(typedEntry("接着说")) && !items.contains(typedEntry("新的事")))
        #expect(model.requests.last?.items.first == typedEntry("旧的事"))
        #expect(restarted(journal).lastLog == flow.lastLog)
        // 收下时上的那一行随切回被清掉(ADR-0024 4.7 第 8 条):开轮时补回,只有一行、没有标记,排在「已切回」后面
        let shown = feed.messages.indices.filter { feed.messages[$0].kind == .user("接着说", .text) }
        let index = try #require(shown.first)
        #expect(shown.count == 1)
        #expect(feed.messages[index].mark == nil)
        let notice = feed.messages.firstIndex { if case .notice(let text) = $0.kind { return text.hasPrefix("已切回") } else { return false } }
        #expect(notice.map { $0 < index } ?? false)
    }

    @Test("连续切回两次:来回换,列表里始终只有另一本(旧前缀去重,不重复列);重启拼回最后切回的那本")
    func resumeTwice() async throws {
        let journal = tempLedgerJournal("resume-twice")
        let flow = await twoBooks(journal)
        let old = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(old.id) == .done)
        let newer = try #require(await flow.resumableConversations().first)
        #expect(newer.firstSaid == "新的事")
        #expect(await flow.resume(newer.id) == .done)
        #expect(flow.lastLog?.items.first == typedEntry("新的事"))
        #expect(journal.ledgerBooks().count == 2)
        let list = await flow.resumableConversations()
        #expect(list.map(\.firstSaid) == ["旧的事"])
        #expect(restarted(journal).lastLog == flow.lastLog)
    }

    @Test("切回后重新开始:切回的那本(连同切回后说的)归档,列表里两本旧账都在;重启是新的一本")
    func startOverAfterResume() async throws {
        let journal = tempLedgerJournal("resume-restart")
        let flow = await twoBooks(journal)
        let old = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(old.id) == .done)
        await flow.run(typed: "补一句")
        #expect(await flow.startOver() == .done)
        await flow.run(typed: "第三本")
        let list = await flow.resumableConversations()
        #expect(Set(list.compactMap(\.firstSaid)) == ["旧的事", "新的事"])
        #expect(list.first { $0.firstSaid == "旧的事" }?.messageCount == 4)
        #expect(restarted(journal).lastLog?.items.first == typedEntry("第三本"))
        let all = journal.searchLedgers("事", in: DateInterval(start: .distantPast, end: .distantFuture), limit: 10)
        #expect(!all.incomplete)
        #expect(Set(all.hits.map(\.text).filter { $0.contains("旧的事") || $0.contains("新的事") }).count == 2)
    }

    @Test("切回只读一遍旧账:整本读(neededOnly: false)与只读需要的段拼出的账相同")
    func restoreSameForBothReads() async throws {
        let journal = tempLedgerJournal("resume-reads")
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        #expect(flow.lastLog?.viewFloorSeq != nil)
        _ = await flow.startOver()
        let book = try #require(journal.ledgerBooks().dropFirst().first)
        let needed = try #require(journal.loadLedger(head: book.head))
        let whole = try #require(journal.loadLedger(head: book.head, neededOnly: false))
        #expect(whole.segments.count > needed.segments.count)
        #expect(journal.restoreLedger(from: whole) == journal.restoreLedger(from: needed))

        // 旧账最后一轮停在工具调用与结果之间(调了工具、结果还没落账就退出了):两种读法拼出的仍相同
        let last = try #require(journal.restoreLedger(from: needed).conversation.entries.map(\.seq).max())
        let call = AssistantMessage(text: "", calls: [ToolCall(id: "c-dangling", name: "shell")])
        let tail = SessionTape(id: book.head, journal: journal, now: Date.init)
        await tail.record(.ledger(LedgerEntry(seq: last + 1, kind: .item(.assistant(call), .append))))
        let neededTail = try #require(journal.loadLedger(head: book.head))
        let wholeTail = try #require(journal.loadLedger(head: book.head, neededOnly: false))
        let restored = journal.restoreLedger(from: neededTail)
        #expect(restored.conversation.entries.contains { $0.seq == last + 1 })
        #expect(journal.restoreLedger(from: wholeTail) == restored)
    }
}

/// 候选按本记下(M1)
@Suite("切回旧对话·候选缓存", .timeLimit(.minutes(1)))
struct ResumableCacheTests {
    private static func user(_ text: String) -> ConversationItem { .user("用户说:「\(text)」") }

    /// 旧账两段(a1 ← a2)+ 当前这本 b(重新开始,归档 a2)
    private func journal() async -> SessionJournal {
        let journal = tempLedgerJournal("resume-cache")
        let base = Date().addingTimeInterval(-3_600)
        func tape(_ id: String, _ offset: TimeInterval) -> SessionTape {
            SessionTape(id: id, journal: journal, now: { base.addingTimeInterval(offset) })
        }
        let a1 = tape("20261210-100000-aaaaaa", 0)
        await a1.record(.sessionStart(.init(kind: .agent)))
        await a1.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("第一句"), .append))))
        await a1.record(.ledger(LedgerEntry(seq: 2, kind: .item(.assistant(AssistantMessage(text: "好")), .append))))
        let a2 = tape("20261210-110000-cccccc", 60)
        await a2.record(.sessionStart(.init(kind: .agent)))
        await a2.record(.continuation(.init(from: "20261210-100000-aaaaaa", ledgerItems: 2)))
        await a2.record(.ledger(LedgerEntry(seq: 3, kind: .item(Self.user("第二句"), .append))))
        let b = tape("20261211-100000-bbbbbb", 120)
        await b.record(.sessionStart(.init(kind: .agent)))
        await b.record(.ledgerRestart(.init(archived: "20261210-110000-cccccc")))
        await b.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("新的"), .append))))
        return journal
    }

    @Test("记下的本不再读:头一段没变就用记下的;头一段变了才重读")
    func readsOnlyChangedBooks() async throws {
        let journal = await journal()
        let cache = ResumableCache()
        let first = try #require(journal.resumableConversations(cache: cache))
        #expect(first.map(\.messageCount) == [3])
        // 旧账更早的那段没了、头一段没动:用记下的(没重读)
        try FileManager.default.removeItem(at: journal.fileURL(for: "20261210-100000-aaaaaa"))
        #expect(journal.resumableConversations(cache: cache)?.map(\.messageCount) == [3])
        #expect(journal.resumableConversations()?.map(\.messageCount) == [1])  // 不带缓存的确读出了不一样的
        // 头一段改过:重读
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)],
                                              ofItemAtPath: journal.fileURL(for: "20261210-110000-cccccc").path)
        #expect(journal.resumableConversations(cache: cache)?.map(\.messageCount) == [1])
    }

    @Test("查账走两路:切回段接着读切回的那本,另读它归档的那本;那本更早的段没了(清掉的)不因别的本的更早段判不全")
    func searchBothPathsCompleteness() async throws {
        let journal = tempLedgerJournal("resume-search")
        let base = Date().addingTimeInterval(-3_600)
        func tape(_ id: String, _ offset: TimeInterval) -> SessionTape {
            SessionTape(id: id, journal: journal, now: { base.addingTimeInterval(offset) })
        }
        let a1 = tape("20261210-100000-aaaaaa", 0)
        await a1.record(.sessionStart(.init(kind: .agent)))
        await a1.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("甲本的话"), .append))))
        let b1 = tape("20261210-110000-bbbbbb", 60)
        await b1.record(.sessionStart(.init(kind: .agent)))
        await b1.record(.ledgerRestart(.init(archived: "20261210-100000-aaaaaa")))
        await b1.record(.ledger(LedgerEntry(seq: 1, kind: .item(Self.user("乙本前段"), .append))))
        let b2 = tape("20261210-120000-cccccc", 120)
        await b2.record(.sessionStart(.init(kind: .agent)))
        await b2.record(.continuation(.init(from: "20261210-110000-bbbbbb", ledgerItems: 1)))
        await b2.record(.ledger(LedgerEntry(seq: 2, kind: .item(Self.user("乙本后段"), .append))))
        let r = tape("20261210-130000-dddddd", 180)
        await r.record(.sessionStart(.init(kind: .agent)))
        await r.record(.ledgerResume(.init(resumed: "20261210-100000-aaaaaa", archived: "20261210-120000-cccccc")))
        let range = DateInterval(start: base.addingTimeInterval(-60), end: Date())
        let both = journal.searchLedgers("本", in: range)
        #expect(!both.incomplete)
        #expect(both.hits.map(\.text) == ["甲本的话", "乙本前段", "乙本后段"].map { "用户说:「\($0)」" })
        #expect(both.hits.map(\.book) == [0, 1, 1])
        // 乙本更早那段按保留期清掉了:盘上更早的甲本段是别的本里接得上的,不算乙本断链
        try FileManager.default.removeItem(at: journal.fileURL(for: "20261210-110000-bbbbbb"))
        let pruned = journal.searchLedgers("本", in: range)
        #expect(!pruned.incomplete)
        #expect(pruned.hits.map(\.text) == ["甲本的话", "乙本后段"].map { "用户说:「\($0)」" })
    }

    @Test("读盘可取消:每读一本之前看一次,停了交回 nil")
    func cancellable() async throws {
        let journal = await journal()
        var checks = 0
        #expect(journal.resumableConversations(isCancelled: { true }) == nil)
        #expect(journal.resumableConversations(isCancelled: { checks += 1; return false })?.count == 1)
        #expect(checks == 1)
    }
}
