import Foundation
import SessionCore
import Testing
import TestWaits
@testable import AgentCore
@testable import Session

/// 主 Agent 的手动压缩(对话窗口 /compact):空闲时把当前这场对话压一次、落盘、重启接得回;
/// 在跑时不压;账太短说没东西可压;摘要失败、写不进盘各自交代(ADR-0033 第 11.9 节:
/// 事件在内存里追加必然成功,不再有「没存下」分支——写盘失败按出错提示)。
@MainActor
@Suite("主 Agent·手动压缩", .timeLimit(.minutes(1)))
struct MainAgentManualCompactTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")
    private static let long = String(repeating: "话", count: 1_200)

    /// 窗口 12000。账上的一句长话比字数大:打字的标签把原话写了两遍,1200 字实测算 2424 token;加系统提示词与工具约 1572,
    /// 第二轮发请求前估算约 6400——窗口 8000 的触发线正是 6400,原先只剩几十个 token 的余量,主 Agent 的提示词加一条规则就压线了
    /// (压线的话例行检查会先压,这里的前提就不成立)。10000 的触发线是 8000,提示词后来长到又压线了;
    /// 12000 的触发线是 9600。保留尾部是窗口的 16%(1920),装不下一句长话,尾部之前有东西可压
    private static func compaction(draft: String = goodDraft) -> SummaryCompaction {
        SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 12_000)),
                          model: LedgerScriptedModel([AssistantMessage(text: draft)]), modelName: "cheap")
    }

    /// 打一句字、等这一轮做完,带上限。例行压缩要是抢在前面、吃掉了被扣住的摘要请求,这一轮永远不收尾,
    /// 而 settle 不响应取消,套件时限收不回来,测试进程会一直挂着
    private func run(_ flow: MainAgentRunner, _ text: String) async {
        _ = await TestWaits.finished(Task { await flow.run(typed: text) }, within: .seconds(30))
    }

    /// 日志里最后一条压缩结束(没有为 nil)
    private func lastEnd(_ session: SessionLog?) -> CompactionEndData? {
        for event in (session?.snapshotEvents() ?? []).reversed() {
            if case .compactionEnd(let data) = event.data { return data }
        }
        return nil
    }

    private func fileBytes(_ root: URL, _ id: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent("\(id).jsonl"))
    }

    /// 把落盘的事件冷读回来做对照(写租约还在第一套 AgentSessions 手里,读句柄与它并存;
    /// `events(of:)` 对活会话走内存,这里要的是盘上的字节)
    private func storedEvents(_ sessions: AgentSessions, _ id: String) async throws -> [SessionEvent] {
        let handle = try #require(await sessions.persistence?.open(id, access: .read))
        defer { Task { try? await handle.close() } }
        return try await handle.read(offset: nil, length: nil)
    }

    /// 等一个主线程上的条件成立。检查点在压缩收尾时当场报给组装根(`settleCompactionEvents`),这里首查即过;
    /// 留着它是为了报出时点以后若改成异步,红在断言上而不是崩溃
    private func eventually(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        await TestWaits.untilOnMain(sourceLocation: sourceLocation, condition)
    }

    @Test("空闲时手动压缩:日志追加四条压缩事件(开始不带轮号 = 手动),落盘;重启接回同一份日志,下一轮请求以检查点开头")
    func compactsAndPersists() async throws {
        let (sessions, root) = try tempSessions("manual-compact")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = makeMainRunner(model, sessions: sessions, compactor: Self.compaction())
        var checkpoints: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { checkpoints.append($0) }
        await run(flow, "第一句" + Self.long)
        await run(flow, "第二句" + Self.long)
        let session = try #require(flow.session)
        #expect(lastEnd(session) == nil) // 例行检查没压

        #expect(await flow.compact() == .done)
        let events = session.snapshotEvents()
        let start = events.first { if case .compactionStart = $0.data { return true } else { return false } }
        guard case .compactionStart(let record)? = start?.data else { Issue.record("没有压缩开始"); return }
        #expect(record.turn == nil) // 手动压缩在两次运行之间做:压缩开始不带轮号(自动的带)
        #expect(lastEnd(session)?.error == nil)
        #expect(await eventually { checkpoints.count == 1 })

        // 落盘:冷读回来的日志与内存里的一致(重启能接回同一份)
        #expect(try await storedEvents(sessions, session.id) == events)

        await run(flow, "第三句")
        let next = try #require(model.requests.last)
        guard case .user(let first)? = next.items.first else { Issue.record("请求开头不是检查点"); return }
        #expect(first == CheckpointTemplate.render(Self.goodDraft))
    }

    @Test("账太短:没东西可压,日志不动、不写盘")
    func nothingToCompact() async throws {
        let (sessions, root) = try tempSessions("manual-nothing")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions,
                                  compactor: Self.compaction())
        #expect(await flow.compact() == .nothingToCompact) // 一句都还没说
        #expect(flow.session == nil)
        await run(flow, "你好")
        let session = try #require(flow.session)
        let before = session.snapshotEvents()
        try await sessions.store.flush(session)
        let bytes = try fileBytes(root, session.id)
        #expect(await flow.compact() == .nothingToCompact)
        #expect(session.snapshotEvents() == before)
        try await sessions.store.flush(session)
        #expect(try fileBytes(root, session.id) == bytes) // 没有新的字节:连压缩开始都没记
    }

    @Test("主 Agent 在跑时不压:返回 busy,日志不动")
    func busyWhileRunning() async throws {
        let (sessions, root) = try tempSessions("manual-busy")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ControlledModel([ControlledModel.say("好")], holding: [1])
        let flow = makeMainRunner(model, sessions: sessions, compactor: Self.compaction())
        flow.receive(.person(id: "typed:做着", source: .text, transcript: "做着"))
        await model.waitForRequests(1)
        #expect(await flow.compact() == .busy)
        model.release(1)
        await flow.settle()
        #expect(lastEnd(flow.session) == nil)
    }

    @Test("摘要失败:返回失败原因,日志上记开始与带原因的结束(同自动压缩)")
    func summaryFailure() async throws {
        let (sessions, root) = try tempSessions("manual-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions,
                                  compactor: Self.compaction(draft: ""))
        await run(flow, "第一句" + Self.long)
        await run(flow, "第二句" + Self.long)
        guard case .failed(let why) = await flow.compact() else { Issue.record("应当失败"); return }
        #expect(why == "输出为空")
        #expect(lastEnd(flow.session)?.error == "输出为空")
        // 落盘(含两条失败记录):冷读回来与内存里的一致
        let session = try #require(flow.session)
        try await sessions.store.flush(session)
        #expect(try await storedEvents(sessions, session.id) == session.snapshotEvents())
    }

    @Test("压缩记录写不进盘:不算压完,按出错提示;事件已在内存里、检查点照报(ADR-0033 第 11.9 节:「没存下」分支退役)")
    func writeFailureReportsError() async throws {
        let (sessions, root) = try tempSessions("manual-write-fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions,
                                  compactor: Self.compaction())
        await run(flow, "第一句" + Self.long)
        await run(flow, "第二句" + Self.long)
        let session = try #require(flow.session)
        try await sessions.store.flush(session)
        var checkpoints: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { checkpoints.append($0) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("\(session.id).jsonl")) // 一行也写不进
        guard case .failed(let why) = await flow.compact() else { Issue.record("应当报错"); return }
        #expect(why.hasPrefix("会话记录没写进"))
        // 压缩在内存里已经做完:开始与结束照常记了;检查点照报(内存里的日志是事实,盘上的失败另行响亮提示)
        let events = session.snapshotEvents()
        #expect(events.contains { if case .compactionStart = $0.data { return true } else { return false } })
        #expect(lastEnd(session)?.error == nil)
        #expect(await eventually { checkpoints.count == 1 })
    }

    @Test("压缩期间来的一句排在压缩之后:重启接回的日志与内存里的一致")
    func inputDuringCompactionSurvivesRestart() async throws {
        let (sessions, root) = try tempSessions("manual-order")
        defer { try? FileManager.default.removeItem(at: root) }
        let summarizer = ControlledModel([AssistantMessage(text: Self.goodDraft)], holding: [1])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 12_000)),
                                           model: summarizer, modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions, compactor: compaction)
        await run(flow, "第一句" + Self.long)
        await run(flow, "第二句" + Self.long)

        let work = Task { await flow.compact() }
        await summarizer.waitForRequests(1)
        flow.receive(.person(id: "typed:第三句", source: .text, transcript: "第三句"))
        summarizer.release(1)
        #expect(await TestWaits.value(work) == .done) // 实现退化、压缩不收尾时当场报红,而不是挂死
        await flow.settle()
        let session = try #require(flow.session)
        // 收下的那句进了收件口,下一轮开轮才入账;日志最后落在这轮的回复上
        #expect(session.userTexts.contains("〔打字 · typed:第三句〕\n用户说:「第三句」"))
        #expect(session.assistantTexts.last == "好")
        // 落盘:冷读回来与内存里的一致
        try await sessions.store.flush(session)
        #expect(try await storedEvents(sessions, session.id) == session.snapshotEvents())
    }

    @Test("压缩中停止(Esc):摘要请求随之取消,返回 cancelled,检查点不报;忙闲随之报出;之后再压照常")
    func stopCancelsCompaction() async throws {
        let (sessions, root) = try tempSessions("manual-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let summarizer = ControlledModel([AssistantMessage(text: Self.goodDraft)], holding: [1])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 12_000)),
                                           model: summarizer, modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions, compactor: compaction)
        var checkpoints: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { checkpoints.append($0) }
        var compacting: [Bool] = []
        flow.onCompactingChanged = { compacting.append($0) }
        await run(flow, "第一句" + Self.long)
        await run(flow, "第二句" + Self.long)
        let session = try #require(flow.session)
        let before = session.snapshotEvents()

        let work = Task { await flow.compact() }
        await summarizer.waitForRequests(1)
        #expect(flow.isCompacting)
        flow.stop()
        #expect(await TestWaits.value(work) == .cancelled) // 实现退化、压缩不收尾时当场报红,而不是挂死
        #expect(!flow.isCompacting)
        #expect(compacting == [true, false])
        // 压缩开始是当作锁先落的(读到「有开始没结束」就是上次没做完的压缩),结束没落;检查点没入账、没报
        let after = session.snapshotEvents()
        #expect(after.count == before.count + 1)
        guard case .compactionStart? = after.last?.data else { Issue.record("多出来的应当是压缩开始"); return }
        #expect(lastEnd(session) == nil)
        #expect(checkpoints.isEmpty)

        #expect(await flow.compact() == .done) // 第二次请求不挂住
        #expect(await eventually { checkpoints.count == 1 })
    }
}
