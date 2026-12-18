import Foundation
import Testing
import AgentCore
@testable import Session

/// 切回旧对话(/resume,ADR-0032;ADR-0033 第 11.4 节):一场对话一条会话——「重新开始」归档当前那一场,
/// 切回是接回那一场;列表只列账上有话的旧对话;在跑时不切;切不回来当前对话不丢;保留期按会话文件的修改时间算。
@MainActor
@Suite("切回旧对话", .timeLimit(.minutes(1)))
struct ResumeConversationTests {
    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    /// 一句打字入账后的写法(id 用运行器 `run(typed:)` 的「typed:」前缀)
    private static func typedEntry(_ text: String) -> String { "〔打字 · typed:\(text)〕\n用户说:「\(text)」" }

    /// 请求历史里第一条用户的话(发回给模型的那份)
    private static func firstUser(_ request: ModelRequest?) -> String? {
        guard case .user(let text)? = request?.items.first else { return nil }
        return text
    }

    private static func notices(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .notice(let text) = $0.kind { return text } else { return nil } }
    }

    private static func said(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .user(let text, _) = $0.kind { return text } else { return nil } }
    }

    /// 旧的事 → 重新开始 → 新的事
    private func twoBooks(_ sessions: AgentSessions, feed: ChatFeed = ChatFeed(),
                          model: LedgerScriptedModel = LedgerScriptedModel([AssistantMessage(text: "好")])) async throws -> MainAgentRunner {
        let flow = makeMainRunner(model, sessions: sessions, feed: feed)
        await flow.run(typed: "旧的事")
        _ = await flow.startOver()
        await flow.run(typed: "新的事")
        await flow.flush()
        return flow
    }

    /// 重启后的新进程:新的会话核心 + 新的运行器,接回最近一场有内容的对话
    private func restarted(_ root: URL) async throws -> MainAgentRunner {
        let sessions = try AgentSessions(root: root) { _ in }
        let runner = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions)
        await runner.recover()
        return runner
    }

    @Test("列表:只列账上有话的旧对话(当前这场除外),带第一句原话与条数")
    func listsArchivedBooks() async throws {
        let (sessions, root) = try tempSessions("resume-list")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = try await twoBooks(sessions)
        let list = await flow.resumableConversations()
        #expect(list.count == 1)
        #expect(list.first?.firstSaid == "旧的事")
        #expect(list.first?.messageCount == 2)
        #expect(list.first?.id != flow.session?.id)
    }

    @Test("切回:接回旧的那一场,列表显示它的历史并提示;重启接回的是切回的那一场;刚才那场进了列表")
    func resumeSwitchesLedger() async throws {
        let (sessions, root) = try tempSessions("resume-switch")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = try await twoBooks(sessions, feed: feed, model: model)
        let target = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(target.id) == .done)
        let resumed = try #require(flow.session)
        #expect(resumed.userTexts.first == Self.typedEntry("旧的事"))
        #expect(Self.said(feed) == ["旧的事"])
        #expect(Self.notices(feed).last == "已切回 \(MainAgentRunner.resumeTime(target.lastAt)) 的对话")

        // 切回的这场接着说:模型看得到旧账
        await flow.run(typed: "接着说")
        #expect(Self.firstUser(model.requests.last) == Self.typedEntry("旧的事"))

        // 重启:接回的是切回的那一场,刚才那场进了列表
        await abandonProcess(flow, sessions: sessions)
        let reborn = try await restarted(root)
        #expect(reborn.session?.id == resumed.id)
        let list = await reborn.resumableConversations()
        #expect(list.map(\.firstSaid) == ["新的事"])

        // 翻记录查账:切回时归档的那一场照样查得到
        let hits = await sessions.search("新的事", in: DateInterval(start: .distantPast, end: .distantFuture)).hits
        #expect(hits.contains { $0.text.contains("新的事") && $0.book > 0 })
    }

    @Test("切回后对话列表显示整场历史:压缩前的原话也在,压缩点有分隔")
    func resumeShowsWholeHistory() async throws {
        let (sessions, root) = try tempSessions("resume-history")
        defer { try? FileManager.default.removeItem(at: root) }
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let feed = ChatFeed()
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions, feed: feed, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        let old = try #require(flow.session)
        #expect(old.snapshotEvents().contains { if case .compactionSummary = $0.data { true } else { false } })  // 压缩过
        _ = await flow.startOver()
        await flow.run(typed: "新的事")
        let target = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(target.id) == .done)
        #expect(flow.session?.id == old.id)  // 同一份日志,进程里换了个对象
        #expect(await feedSettled { Self.said(feed) == (1...6).map { "第\($0)句" + long } })
        #expect(Self.notices(feed).contains(ChatFeed.compactedDivider))
    }

    @Test("主 Agent 在跑时不切:返回 busy")
    func busyWhileRunning() async throws {
        let (sessions, root) = try tempSessions("resume-busy")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = try await twoBooks(sessions)
        let target = try #require(await flow.resumableConversations().first)
        flow.receive(.person(id: "typed:做着", source: .text, transcript: "做着"))
        #expect(await flow.resume(target.id) == .busy)
        await flow.settle()
    }

    @Test("没有这场:乱写的 id、当前这场都答 notFound,什么都不动")
    func notFound() async throws {
        let (sessions, root) = try tempSessions("resume-missing")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = try await twoBooks(sessions)
        let current = flow.session?.id
        #expect(await flow.resume("20200101-000000-abcdef") == .notFound)
        #expect(await flow.resume("../../etc") == .notFound)
        #expect(await flow.resume(try #require(current)) == .notFound)
        #expect(flow.session?.id == current)
    }

    @Test("切回的那一场读不回来:不切,当前对话不丢,提示用户(先把目标接回来,接不回当前这场原样不动,ADR-0033 第 11.4 节)")
    func unreadableTargetKeepsCurrent() async throws {
        let (sessions, root) = try tempSessions("resume-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let flow = try await twoBooks(sessions, feed: feed)
        let target = try #require(await flow.resumableConversations().first)
        let before = (flow.session?.id, Self.said(feed), flow.session?.snapshotEvents().count)
        // 把要切回的那一场的事件写坏(头不动,列表还列得出它):接不回来;
        // 投影缓存一并去掉:缓存里的消息列表算内容,文件读不出就真的没有可接的内容了
        let file = root.appendingPathComponent("\(target.id).jsonl")
        var lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
        lines[1] = "不是事件"
        try lines.joined(separator: "\n").data(using: .utf8)!.write(to: file)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("session_projcache"))
        #expect(await flow.resume(target.id) == .notFound)
        #expect(flow.session?.id == before.0)
        #expect(flow.session?.snapshotEvents().count == before.2)  // 当前这场一个事件都没多
        #expect(Self.said(feed) == before.1)
        #expect(Self.notices(feed).last == "这场对话读不回来,没有切回")
        // 重启接回的还是当前这场(坏了的那场账上没有话,跳过)
        await abandonProcess(flow, sessions: sessions)
        let reborn = try await restarted(root)
        #expect(reborn.session?.id == before.0)
    }

    @Test("清理:按会话文件的修改时间算保留期;最新一场对话、活着的会话不删(账段保护随「段」退役,ADR-0033 第 11.1 节第 11 条)")
    func pruneByFileAge() async throws {
        let (sessions, root) = try tempSessions("resume-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }  // 第一场,带压缩
        _ = await flow.startOver()
        await flow.run(typed: "第二场")
        await flow.flush()
        _ = await flow.startOver()
        await flow.run(typed: "第三场")
        await flow.flush()
        #expect(await sessions.stored(kind: AgentSessions.dialogueKind).count == 3)

        let manager = FileManager.default
        let fresh = Date().addingTimeInterval(-86_400)
        let stale = Date().addingTimeInterval(-40 * 86_400)
        // 最近改动过的在前:第三场(活着)、第二场、第一场
        let all = await sessions.stored(kind: AgentSessions.dialogueKind)
        try manager.setAttributes([.modificationDate: stale],
                                  ofItemAtPath: root.appendingPathComponent("\(all[2].header.id).jsonl").path)
        try manager.setAttributes([.modificationDate: fresh],
                                  ofItemAtPath: root.appendingPathComponent("\(all[1].header.id).jsonl").path)
        await sessions.prune()
        // 第一场过了保留期,整场删;第二场还在保留期内,归档的旧对话照常保留
        let after = await sessions.stored(kind: AgentSessions.dialogueKind)
        #expect(after.map { $0.header.id } == [all[0].header.id, all[1].header.id])
        #expect(await flow.resumableConversations().map(\.firstSaid) == ["第二场"])

        // 第二场也过期了:整场照常清
        try manager.setAttributes([.modificationDate: stale],
                                  ofItemAtPath: root.appendingPathComponent("\(all[1].header.id).jsonl").path)
        await sessions.prune()
        #expect(await sessions.stored(kind: AgentSessions.dialogueKind).map { $0.header.id } == [all[0].header.id])
        #expect(!manager.fileExists(atPath: root.appendingPathComponent("\(all[1].header.id).jsonl").path))
    }
}
