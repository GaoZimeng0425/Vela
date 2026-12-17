import Foundation
import Testing
@testable import AgentCore
@testable import Session

/// 切回旧对话(/resume,ADR-0032):列出「重新开始」归档的旧账,切回去接着记;当前这本照常归档;
/// 重启拼回的是切回的那本;对话列表显示整本历史;在跑时不切;切回失败不丢当前对话;旧账还要用的段受保护。
@MainActor
@Suite("切回旧对话", .timeLimit(.minutes(1)))
struct ResumeConversationTests {
    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    private static func notices(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .notice(let text) = $0.kind { return text } else { return nil } }
    }

    private static func said(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .user(let text, _) = $0.kind { return text } else { return nil } }
    }

    /// 旧的事 → 重新开始 → 新的事
    private func twoBooks(_ journal: SessionJournal, feed: ChatFeed = ChatFeed(),
                          model: LedgerScriptedModel = LedgerScriptedModel([AssistantMessage(text: "好")])) async -> MainAgentRunner {
        let flow = makeMainRunner(model, journal: journal, feed: feed)
        await flow.run(typed: "旧的事")
        _ = await flow.startOver()
        await flow.run(typed: "新的事")
        return flow
    }

    @Test("列表:只列归档的旧账(当前这本除外),带第一句原话与条数")
    func listsArchivedBooks() async throws {
        let journal = tempLedgerJournal("resume-list")
        let flow = await twoBooks(journal)
        let list = await flow.resumableConversations()
        #expect(list.count == 1)
        #expect(list.first?.firstSaid == "旧的事")
        #expect(list.first?.messageCount == 2)
        #expect(list.first?.id != flow.lastSessionID)
    }

    @Test("切回:内存账换成旧的那本,列表显示它的历史并提示;重启拼回的是切回的那本;刚才那本进了列表")
    func resumeSwitchesLedger() async throws {
        let journal = tempLedgerJournal("resume-switch")
        let feed = ChatFeed()
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = await twoBooks(journal, feed: feed, model: model)
        let target = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(target.id) == .done)
        #expect(flow.lastLog?.items.first == typedEntry("旧的事"))
        #expect(Self.said(feed) == ["旧的事"])
        #expect(Self.notices(feed).last == "已切回 \(MainAgentRunner.resumeTime(target.lastAt)) 的对话")

        let restarted = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)
        let list = await restarted.resumableConversations()
        #expect(list.map(\.firstSaid) == ["新的事"])

        await flow.run(typed: "接着说")
        #expect(model.requests.last?.items.first == typedEntry("旧的事"))
        let again = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(again.lastLog == flow.lastLog)
        // 翻记录查账:切回时归档的那本照样查得到
        let hits = journal.searchLedgers("新的事", in: DateInterval(start: .distantPast, end: .distantFuture)).hits
        #expect(hits.contains { $0.text.contains("新的事") && $0.book > 0 })
    }

    @Test("切回后对话列表显示整本历史:压缩前的原话也在,压缩点有分隔;主 Agent 的模型视图仍按视图下界")
    func resumeShowsWholeHistory() async throws {
        let journal = tempLedgerJournal("resume-history")
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let feed = ChatFeed()
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, feed: feed, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        let old = try #require(flow.lastLog)
        #expect(old.viewFloorSeq != nil)  // 压缩过
        _ = await flow.startOver()
        await flow.run(typed: "新的事")
        let target = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(target.id) == .done)
        #expect(flow.lastLog == old)
        #expect(Self.said(feed) == (1...6).map { "第\($0)句" + long })
        #expect(Self.notices(feed).contains(ChatFeed.compactedDivider))
    }

    @Test("主 Agent 在跑时不切:返回 busy")
    func busyWhileRunning() async throws {
        let journal = tempLedgerJournal("resume-busy")
        let flow = await twoBooks(journal)
        let target = try #require(await flow.resumableConversations().first)
        flow.receive(.person(id: "typed:做着", source: .text, transcript: "做着"))
        #expect(await flow.resume(target.id) == .busy)
        await flow.settle()
    }

    @Test("没有这本:乱写的 id、当前这本都答 notFound,什么都不动")
    func notFound() async throws {
        let journal = tempLedgerJournal("resume-missing")
        let flow = await twoBooks(journal)
        let before = (flow.lastLog, flow.lastSessionID)
        #expect(await flow.resume("20200101-000000-abcdef") == .notFound)
        #expect(await flow.resume("../../etc") == .notFound)
        #expect(await flow.resume(try #require(flow.lastSessionID)) == .notFound)
        #expect(flow.lastLog == before.0 && flow.lastSessionID == before.1)
    }

    @Test("切回那一段写不进会话记录:不切,当前对话不丢,提示用户")
    func writeFailureKeepsCurrent() async throws {
        let journal = tempLedgerJournal("resume-fail")
        let feed = ChatFeed()
        let flow = await twoBooks(journal, feed: feed)
        let target = try #require(await flow.resumableConversations().first)
        let before = (flow.lastLog, flow.lastSessionID, Self.said(feed))
        let manager = FileManager.default
        try manager.setAttributes([.immutable: true], ofItemAtPath: journal.directory.path)
        let outcome = await flow.resume(target.id)
        try manager.setAttributes([.immutable: false], ofItemAtPath: journal.directory.path)
        #expect(outcome == .notSaved)
        #expect(flow.lastLog == before.0 && flow.lastSessionID == before.1)
        #expect(Self.said(feed) == before.2)
        #expect(Self.notices(feed).last == "没能写入会话记录,没有切回:对话照旧接着")
        let restarted = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)
    }

    @Test("清理:旧账最新一段还在保留期内,它还要用的段不按各段年龄删;最新一段也过期了,整本照常清")
    func pruneProtectsFreshArchivedBook() async throws {
        let journal = tempLedgerJournal("resume-prune")
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        _ = await flow.startOver()
        await flow.run(typed: "新的事")
        let book = try #require(journal.ledgerBooks().dropFirst().first)
        #expect(book.segmentIDs.count > 2)
        let restored = journal.loadLedger(head: book.head).map(journal.restoreLedger(from:))?.conversation
        let manager = FileManager.default
        let old = Date().addingTimeInterval(-40 * 86_400)
        func age(_ ids: [String]) throws {
            for id in ids { try manager.setAttributes([.modificationDate: old], ofItemAtPath: journal.fileURL(for: id).path) }
        }
        try age(Array(book.segmentIDs.dropFirst()))
        journal.prune(keepingDays: 30)
        #expect(journal.loadLedger(head: book.head).map(journal.restoreLedger(from:))?.conversation == restored)

        try age([book.head])
        journal.prune(keepingDays: 30)
        #expect(!manager.fileExists(atPath: journal.fileURL(for: book.head).path))
        #expect(await flow.resumableConversations().isEmpty)
    }
}
