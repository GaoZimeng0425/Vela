import AgentCore
import Foundation
import SessionCore
import Testing
@testable import Session

/// 长期会话的出口(ADR-0024 4.3 第 7 条、4.8 第 7 条;ADR-0033 第 11.6 节):摘要连续失败提示用户;
/// 启动恢复接回最近一场有内容的对话;「重新开始」搁下旧对话、另起一场。
@MainActor
@Suite("长期会话·出口", .timeLimit(.minutes(5)))
struct LongSessionExitTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

    private static func makeFlow(_ model: any LanguageModel, sessions: AgentSessions, feed: ChatFeed = ChatFeed(),
                                 compactor: any Compacting = NoCompaction()) -> MainAgentRunner {
        makeMainRunner(model, sessions: sessions, feed: feed, compactor: compactor)
    }

    private static func notices(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .notice(let text) = $0.kind { return text } else { return nil } }
    }

    /// 打一句字的账上写法(id 按原话定,测试里可预知)
    private static func typedEntry(_ text: String) -> ConversationItem {
        .user(EventInputLabel.render(source: .text, title: "typed:\(text)", body: "用户说:「\(text)」"))
    }

    /// 把落盘的事件原样冷读回来(重启拼回的内容就是它;活会话的 `events(of:)` 走内存,
    /// 接回的活日志末尾还会多一条生命周期的 session/end-seed 标记,这里要的是盘上的字节)
    private func diskEvents(_ sessions: AgentSessions, _ id: String) async throws -> [SessionEvent] {
        let handle = try #require(await sessions.persistence?.open(id, access: .read))
        defer { Task { try? await handle.close() } }
        return try await handle.read(offset: nil, length: nil)
    }

    /// 日志末尾连续的摘要失败次数(与 `MainAgentRunner.trailingFailureStreak` 看同一段)
    private static func streak(_ session: SessionLog?) -> Int {
        var count = 0
        for event in (session?.snapshotEvents() ?? []).reversed() {
            guard case .compactionEnd(let data) = event.data else { continue }
            guard data.error != nil else { break }
            count += 1
        }
        return count
    }

    @Test("摘要每次运行都失败:连续第 3 次时消息列表里提示一次;重启接着数、不再重复提示")
    func repeatedSummaryFailureNotifies() async throws {
        let (sessions, root) = try tempSessions("summary-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 3_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: "")]))
        let flow = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions, feed: feed, compactor: compaction)
        let long = String(repeating: "话", count: 1_200)
        var failures = 0
        for n in 1...8 {
            await flow.run(typed: "第\(n)句" + long)
            failures = Self.streak(flow.session)
            // 到阈值之前不提示;到了之后只提示过一次(只在正好到阈值那一次)
            let shown = Self.notices(feed).filter { $0.contains("没能整理成检查点") }.count
            #expect(shown == (failures >= 3 ? 1 : 0), "第 \(n) 次运行,连续失败 \(failures)")
        }
        #expect(failures >= 4)
        #expect(Self.streak(flow.session) == failures)
        // 重启接着数:接回时这段失败算已经提示过,再失败一次也不重复提示
        await abandonProcess(flow, sessions: sessions)
        let reborn = try AgentSessions(root: root) { _ in }
        let feedAfter = ChatFeed()
        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: reborn, feed: feedAfter, compactor: compaction)
        let restored = try #require(await reborn.latestDialogue())
        restarted.restore(restored)
        await restarted.run(typed: "第9句" + long)
        #expect(Self.streak(restarted.session ?? restored) == failures + 1)
        #expect(Self.notices(feedAfter).filter { $0.contains("没能整理成检查点") }.isEmpty)
    }

    @Test("启动恢复接回最近一场有内容的对话:接着它记,第一次请求带着旧账(ADR-0033 第 11.6 节)")
    func startupRecoveryCarriesTheOldDialogue() async throws {
        let (sessions, root) = try tempSessions("background-restore")
        defer { try? FileManager.default.removeItem(at: root) }
        // 上一场对话:一句旧的话
        let old = try sessions.create(kind: AgentSessions.dialogueKind, model: "glm")
        try old.append(.userMessage(UserMessage(id: "typed:旧的事", content: [.text(TextBlock(text: "〔打字 · typed:旧的事〕\n用户说:「旧的事」"))],
                                                source: .user)), surfaceOp: .append)
        await sessions.retire(old) // 落盘并放开(模拟进程退出)

        let reborn = try AgentSessions(root: root) { _ in }
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = Self.makeFlow(model, sessions: reborn)
        await flow.recover() // 启动恢复排在运行链上
        await flow.run(typed: "新的事")
        let first = try #require(model.requests.first)
        #expect(first.items.first == Self.typedEntry("旧的事"))
        let session = try #require(flow.session)
        #expect(session.userTexts.first == "〔打字 · typed:旧的事〕\n用户说:「旧的事」")
        #expect(session.userTexts.count == 2) // 旧的一句 + 新的一句,接着同一场记
    }

    @Test("重新开始:旧对话搁下(文件还在),另起一场、记谱系;新的一场还没说话就重启,接回的是上一场有内容的旧对话(ADR-0033 第 11.6 节)")
    func startOverArchivesLedger() async throws {
        let (sessions, root) = try tempSessions("start-over")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = Self.makeFlow(model, sessions: sessions, feed: feed)
        await flow.run(typed: "旧的事")
        let old = try #require(flow.session)
        let oldFile = root.appendingPathComponent("\(old.id).jsonl")
        #expect(await flow.startOver() == .done)
        // 另起了一场:只有谱系记录;旧的一场搁下、原样留着
        let fresh = try #require(flow.session)
        #expect(fresh.id != old.id)
        #expect(fresh.records(.ledgerRestart).count == 1)
        #expect(Self.notices(feed) == ["已重新开始:旧的归档,照常保留 30 天"])
        _ = try await sessions.store.flush(fresh)
        // 什么也没说就重启:新的一场没有内容,接回的是上一场有内容的旧对话
        let idleRoot = try AgentSessions(root: root) { _ in }
        let idle = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: idleRoot)
        await idle.recover()
        #expect(idle.session?.id == old.id)
        await abandonProcess(idle, sessions: idleRoot) // 不放开的话它还占着旧的一场,也可能晚一步写它

        await flow.run(typed: "新的事")
        let first = try #require(model.requests.last)
        #expect(first.items.first == Self.typedEntry("新的事"))
        #expect(!first.items.contains(Self.typedEntry("旧的事")))
        _ = try await sessions.store.flush(try #require(flow.session))
        await sessions.retire(try #require(flow.session)) // 放开写盘句柄
        // 落盘的字节与内存里一致;重启接回读到的是新的一场
        #expect(try await diskEvents(sessions, fresh.id) == flow.session?.snapshotEvents())
        let restarted = try AgentSessions(root: root) { _ in }
        let reopened = try #require(await restarted.latestDialogue())
        #expect(reopened.id == fresh.id)
        #expect(FileManager.default.fileExists(atPath: oldFile.path))
    }

    @Test("主 Agent 在跑时不重新开始:返回 busy,账与界面不动")
    func startOverRefusedWhileRunning() async throws {
        let (sessions, root) = try tempSessions("start-over-busy")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ControlledModel([ControlledModel.say("好")], holding: [1])
        let flow = Self.makeFlow(model, sessions: sessions)
        flow.receive(.person(id: "typed:旧的事", source: .text, transcript: "旧的事"))
        await model.waitForRequests(1)
        #expect(await flow.startOver() == .busy)
        model.release(1)
        await flow.settle()
        #expect(flow.session?.userTexts.first == "〔打字 · typed:旧的事〕\n用户说:「旧的事」")
        #expect(flow.session?.records(.ledgerRestart).isEmpty == true)
    }

    @Test("旧的一场写不进盘:不重新开始,账与界面都不清,提示用户")
    func startOverWriteFailureKeepsLedger() async throws {
        let (sessions, root) = try tempSessions("start-over-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let flow = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions, feed: feed)
        await flow.run(typed: "旧的事")
        let session = try #require(flow.session)
        _ = try await sessions.store.flush(session)
        // 一条还没落盘的改动 + 文件改成只读:重新开始前的那次排空必然写不进
        try session.append(.plugin(PluginRecord(type: VelaRecordType.compactionAnomaly.rawValue,
                                                data: .object(["note": .string("测试用")]))))
        try FileManager.default.setAttributes([.posixPermissions: 0o444],
                                              ofItemAtPath: root.appendingPathComponent("\(session.id).jsonl").path)
        let before = feed.messages.count
        #expect(await flow.startOver() == .notSaved)
        #expect(flow.session?.id == session.id)
        #expect(flow.session?.userTexts.first == "〔打字 · typed:旧的事〕\n用户说:「旧的事」")
        #expect(feed.messages.count == before + 1)
        #expect(Self.notices(feed).last == "没能写入会话记录,没有重新开始:对话照旧接着")
    }

    @Test("从这里另开一条对话:以到那一轮为止的记录造一场新的并切过去;原来那场原样留着,/resume 里切得回(ADR-0059 第四批)")
    func forkDialogueBranchesTheLedger() async throws {
        let (sessions, root) = try tempSessions("fork-dialogue")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let model = LedgerScriptedModel([AssistantMessage(text: "答")])
        let flow = Self.makeFlow(model, sessions: sessions, feed: feed)
        await flow.run(typed: "第一句")
        await flow.run(typed: "第二句")
        let old = try #require(flow.session)
        // 分叉点:第一轮那条回复(第一条回复事件)之后
        let firstReply = try #require(old.snapshotEvents().first { if case .assistantMessage = $0.data { return true } else { return false } })
        #expect(await flow.forkDialogue(afterReply: firstReply.seq.value) == .done)

        let child = try #require(flow.session)
        #expect(child.id != old.id)
        #expect(child.header.vela?.kind == AgentSessions.dialogueKind) // 还是一场对话,/resume 的清单认得
        #expect(child.header.parentSession == old.id)
        #expect(child.userTexts == ["〔打字 · typed:第一句〕\n用户说:「第一句」"]) // 只带到第一轮
        #expect(Self.notices(feed).last == "已从这里另开一条对话;原来的那场在 /resume 里")

        // 新的一场接着记:下一次请求带着第一轮的旧账,没有第二轮
        await flow.run(typed: "换个说法")
        let request = try #require(model.requests.last)
        #expect(request.items.contains(Self.typedEntry("第一句")))
        #expect(!request.items.contains(Self.typedEntry("第二句")))

        // 原来那场在 /resume 的清单里;切回去它原样还在(两句都在)
        #expect(await flow.resumableConversations().map(\.id) == [old.id])
        #expect(await flow.resume(old.id) == .done)
        #expect(flow.session?.id == old.id)
        #expect(flow.session?.userTexts.count == 2)
        _ = try await sessions.store.flush(try #require(flow.session))
        await sessions.retire(try #require(flow.session)) // 放开写盘句柄,临时目录才删得掉
    }

    @Test("另开一条对话时当前这场写不进盘:不换,分出来的那场连文件一起撤掉——/resume 里不多出一场,重启也不会接回它")
    func forkDialogueWriteFailureDiscardsChild() async throws {
        let (sessions, root) = try tempSessions("fork-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = ChatFeed()
        let flow = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "答")]), sessions: sessions, feed: feed)
        await flow.run(typed: "第一句")
        let session = try #require(flow.session)
        _ = try await sessions.store.flush(session)
        // 一条还没落盘的改动 + 文件改成只读:换场前的那次排空必然写不进(做法同「重新开始」那条)
        try session.append(.plugin(PluginRecord(type: VelaRecordType.compactionAnomaly.rawValue,
                                                data: .object(["note": .string("测试用")]))))
        let file = root.appendingPathComponent("\(session.id).jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        let before = feed.messages.count
        #expect(await flow.forkDialogue(afterReply: 0) == .notSaved)
        #expect(flow.session?.id == session.id)
        #expect(feed.messages.count == before + 1) // 只多了一行提示
        #expect(Self.notices(feed).last == "没能写入会话记录,没有另开:对话照旧接着")
        // 分出来的那场不在盘上:目录里只有当前这场
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".jsonl") }
        #expect(files == [file.lastPathComponent])
        #expect(await flow.resumableConversations().isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    }
}
