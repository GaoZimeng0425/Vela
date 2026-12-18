import Foundation
import Testing
import AgentCore
import SessionCore
@testable import Session

/// 切回旧对话(/resume,ADR-0032;ADR-0033 第 11.4 节)的次序与多场对话:占位后来的输入接在切回那场;
/// 连续切回、切回后重新开始;翻记录查账覆盖全部对话、读盘可取消。
/// (原「切回只读一遍旧账的两种读法」「按本记下的候选缓存」随「本」与「段」一起退役,ADR-0033 第 11.1 节第 11 条。)
@MainActor
@Suite("切回旧对话·次序与多本账", .timeLimit(.minutes(1)))
struct ResumeConversationFlowTests {
    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    /// 一句打字入账后的写法(id 用运行器 `run(typed:)` 的「typed:」前缀)
    private static func typedEntry(_ text: String) -> String { "〔打字 · typed:\(text)〕\n用户说:「\(text)」" }

    /// 请求历史里第一条用户的话(发回给模型的那份)
    private static func firstUser(_ request: ModelRequest?) -> String? {
        guard case .user(let text)? = request?.items.first else { return nil }
        return text
    }

    /// 旧的事 → 重新开始 → 新的事
    private func twoBooks(_ sessions: AgentSessions, model: LedgerScriptedModel = LedgerScriptedModel([AssistantMessage(text: "好")]),
                          feed: ChatFeed = ChatFeed()) async throws -> MainAgentRunner {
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

    @Test("切回占好位后来的输入:排在切回后面、接着切回的那场做;重启接回的账里有它(同秒写的切回会话不当成更新的那场)")
    func inputAfterClaimLandsInResumedBook() async throws {
        let (sessions, root) = try tempSessions("resume-order")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let feed = ChatFeed()
        let flow = try await twoBooks(sessions, model: model, feed: feed)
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
        let resumed = try #require(flow.session)
        let said = resumed.userTexts
        #expect(said.first == Self.typedEntry("旧的事"))
        #expect(said.contains(Self.typedEntry("接着说")) && !said.contains(Self.typedEntry("新的事")))
        #expect(Self.firstUser(model.requests.last) == Self.typedEntry("旧的事"))
        await flow.flush()
        await abandonProcess(flow, sessions: sessions)
        let reborn = try await restarted(root)
        #expect(reborn.session?.id == resumed.id)
        #expect(reborn.session?.userTexts.contains(Self.typedEntry("接着说")) == true)
        // 收下时上的那一行随切回被清掉(ADR-0024 4.7 第 8 条):开轮时补回,只有一行、没有标记,排在「已切回」后面
        #expect(await feedSettled { feed.messages.filter { $0.kind == .user("接着说", .text) }.count == 1 })
        let shown = feed.messages.indices.filter { feed.messages[$0].kind == .user("接着说", .text) }
        let index = try #require(shown.first)
        #expect(feed.messages[index].mark == nil)
        let notice = feed.messages.firstIndex { if case .notice(let text) = $0.kind { return text.hasPrefix("已切回") } else { return false } }
        #expect(notice.map { $0 < index } ?? false)
    }

    @Test("连续切回两次:来回换,列表里始终只有另一场(旧前缀去重,不重复列);重启接回最后切回的那场")
    func resumeTwice() async throws {
        let (sessions, root) = try tempSessions("resume-twice")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = try await twoBooks(sessions)
        let old = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(old.id) == .done)
        let resumed = try #require(flow.session)
        let newer = try #require(await flow.resumableConversations().first)
        #expect(newer.firstSaid == "新的事")
        #expect(await flow.resume(newer.id) == .done)
        #expect(flow.session?.userTexts.first == Self.typedEntry("新的事"))
        #expect(await sessions.stored(kind: AgentSessions.dialogueKind).count == 2)
        let list = await flow.resumableConversations()
        #expect(list.map(\.firstSaid) == ["旧的事"])
        await abandonProcess(flow, sessions: sessions)
        let reborn = try await restarted(root)
        #expect(reborn.session?.id == newer.id)  // 最后切回的是「新的事」那场
        #expect(reborn.session?.userTexts.first == Self.typedEntry("新的事"))
    }

    @Test("切回后重新开始:切回的那场(连同切回后说的)归档,列表里两场旧对话都在;重启接回的是新的一场")
    func startOverAfterResume() async throws {
        let (sessions, root) = try tempSessions("resume-restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = try await twoBooks(sessions)
        let old = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(old.id) == .done)
        await flow.run(typed: "补一句")
        #expect(await flow.startOver() == .done)
        await flow.run(typed: "第三场")
        await flow.flush()
        let list = await flow.resumableConversations()
        #expect(Set(list.compactMap(\.firstSaid)) == ["旧的事", "新的事"])
        #expect(list.first { $0.firstSaid == "旧的事" }?.messageCount == 4)
        await abandonProcess(flow, sessions: sessions)
        let reborn = try await restarted(root)
        #expect(reborn.session?.userTexts.first == Self.typedEntry("第三场"))
        let all = await sessions.search("事", in: DateInterval(start: .distantPast, end: .distantFuture), limit: 10)
        #expect(!all.incomplete)
        #expect(Set(all.hits.map(\.text).filter { $0.contains("旧的事") || $0.contains("新的事") }).count == 2)
    }

    @Test("切回只读一遍旧账:消息列表是整场历史(压缩前的原话也在),给模型的历史按检查点摘要(压缩不再换段,ADR-0033 第 11.1 节第 11 条)")
    func restoreReadsTheWholeSession() async throws {
        let (sessions, root) = try tempSessions("resume-reads")
        defer { try? FileManager.default.removeItem(at: root) }
        let long = String(repeating: "话", count: 1_200)
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = makeMainRunner(model, sessions: sessions, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        let old = try #require(flow.session)
        #expect(old.snapshotEvents().contains { if case .compactionSummary = $0.data { true } else { false } })
        _ = await flow.startOver()
        let target = try #require(await flow.resumableConversations().first)
        #expect(await flow.resume(target.id) == .done)
        // 切回后接着问:被压缩盖住的原话不再整段发给模型,历史里是检查点摘要
        await flow.run(typed: "再问一句")
        let texts = model.requests.last?.items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
        #expect(texts?.contains { $0.contains("再问一句") } == true)
        #expect(texts?.contains { $0.contains(Self.goodDraft) } == true)
        #expect((texts ?? []).filter { $0.contains(long) }.count < 6)
    }
}

/// 翻记录查账覆盖全部对话与读盘可取消(原「候选按本记下的缓存」随「本」退役:ADR-0033 第 11.1 节第 11 条,
/// 一场对话一条会话,切回列表的摘要改从投影缓存零盘读)
@Suite("切回旧对话·查账", .timeLimit(.minutes(1)))
struct ResumableSearchTests {
    /// 记次数的计数器(查账的取消钩子是 @Sendable 闭包)
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func tick() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// 一场对话:一句用户的话(id 与修改时间可控;不经运行器)。写完就从登记处拿掉:之后查账走的是文件
    private func dialogue(_ sessions: AgentSessions, root: URL, id: String, text: String,
                          modifiedAt: Date) async throws {
        let session = try await makeStoredSession(sessions, id: id, kind: AgentSessions.dialogueKind)
        try session.append(.userMessage(UserMessage(id: "u", content: [.text(TextBlock(text: "用户说:「\(text)」"))], source: .user)),
                           surfaceOp: .append)
        await sessions.retire(session)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt],
                                              ofItemAtPath: root.appendingPathComponent("\(id).jsonl").path)
    }

    private static let range = DateInterval(start: .distantPast, end: .distantFuture)

    @Test("查账查全部对话:每场各自读,最新改动的记第 0 本、往前依次;有一场读不出时报 incomplete,不让结果悄悄变少")
    func searchCoversEveryDialogue() async throws {
        let (sessions, root) = try tempSessions("resume-search")
        defer { try? FileManager.default.removeItem(at: root) }
        let base = Date().addingTimeInterval(-3_600)
        try await dialogue(sessions, root: root, id: "20261210-100000-aaaaaa", text: "甲本的话", modifiedAt: base)
        try await dialogue(sessions, root: root, id: "20261210-110000-bbbbbb", text: "乙本前段", modifiedAt: base.addingTimeInterval(60))
        try await dialogue(sessions, root: root, id: "20261210-120000-cccccc", text: "乙本后段", modifiedAt: base.addingTimeInterval(120))

        let found = await sessions.search("本", in: Self.range)
        #expect(!found.incomplete)
        #expect(Set(found.hits.map(\.text)) == Set(["用户说:「甲本的话」", "用户说:「乙本前段」", "用户说:「乙本后段」"]))
        // 本按最后改动排:最新的是第 0 本
        #expect(found.hits.first { $0.text.contains("乙本后段") }?.book == 0)
        #expect(found.hits.first { $0.text.contains("乙本前段") }?.book == 1)
        #expect(found.hits.first { $0.text.contains("甲本的话") }?.book == 2)

        // 一场读不出(事件坏了,头还是好的、列表列得出它):报 incomplete,查得到的那几场照常交回。
        // 坏行之后的 turn/end 哨兵行会把记下的损坏当场抛出来(格式扫描的规矩)
        let file = root.appendingPathComponent("20261210-110000-bbbbbb.jsonl")
        var lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
        lines[1] = "不是事件"
        lines.insert("{\"type\":\"turn/end\"}", at: 2)
        try lines.joined(separator: "\n").data(using: .utf8)!.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(60)], ofItemAtPath: file.path)
        let partial = await sessions.search("本", in: Self.range)
        #expect(partial.incomplete)
        #expect(partial.hits.contains { $0.text.contains("甲本的话") })
        #expect(partial.hits.contains { $0.text.contains("乙本后段") })
        #expect(!partial.hits.contains { $0.text.contains("乙本前段") })
    }

    @Test("读盘可取消:每读一场之前看一次,停了就停,已找到的照常交回")
    func cancellable() async throws {
        let (sessions, root) = try tempSessions("resume-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let base = Date().addingTimeInterval(-3_600)
        for (index, text) in ["甲本的话", "乙本的话", "丙本的话"].enumerated() {
            let id = "20261210-1000\(String(format: "%02d", index))-aaaa0\(index)"
            try await dialogue(sessions, root: root, id: id, text: text, modifiedAt: base.addingTimeInterval(Double(index) * 60))
        }
        #expect(await sessions.search("话", in: Self.range, isCancelled: { true }).hits.isEmpty)
        let checks = Counter()
        let found = await sessions.search("话", in: Self.range, isCancelled: { checks.tick(); return false })
        #expect(found.hits.count == 3)
        #expect(checks.value == 3)
    }
}
