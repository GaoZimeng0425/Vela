import Foundation
import Testing
import TestWaits
@testable import AgentCore
@testable import Session

/// 主 Agent 的手动压缩(对话窗口 /compact):空闲时把账压一次、照现有格式落盘、重启拼得回;
/// 在跑时不压;账太短说没东西可压;摘要失败、写不进记录各自交代。
@MainActor
@Suite("主 Agent·手动压缩", .timeLimit(.minutes(1)))
struct MainAgentManualCompactTests {
    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")
    private static let long = String(repeating: "话", count: 1_200)

    /// 窗口 10000。账上的一句长话比字数大:打字的标签把原话写了两遍,1200 字实测算 2424 token;加系统提示词与工具约 1572,
    /// 第二轮发请求前估算约 6400——窗口 8000 的触发线正是 6400,原先只剩几十个 token 的余量,主 Agent 的提示词加一条规则就压线了
    /// (压线的话例行检查会先压,这里的前提就不成立)。10000 的触发线是 8000,余量约 1600。
    /// 保留尾部是窗口的 16%(1600),装不下一句长话,尾部之前有东西可压
    private static func compaction(draft: String = goodDraft) -> SummaryCompaction {
        SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 10_000)),
                          model: LedgerScriptedModel([AssistantMessage(text: draft)]), modelName: "cheap")
    }

    private static func files(_ journal: SessionJournal) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: journal.directory.path)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
    }

    @Test("空闲时手动压缩:账尾追加四条(开始记 manual),落盘;重启拼回同一本账,下一轮请求以检查点开头")
    func compactsAndPersists() async throws {
        let journal = tempLedgerJournal("manual-compact")
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = makeMainRunner(model, journal: journal, compactor: Self.compaction())
        var checkpoints: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { checkpoints.append($0) }
        await flow.run(typed: "第一句" + Self.long)
        await flow.run(typed: "第二句" + Self.long)
        let before = try #require(flow.lastLog)
        #expect(before.latestCompactionEnd == nil)  // 例行检查没压

        #expect(await flow.compact() == .done)
        let after = try #require(flow.lastLog)
        let start = after.entries.first { if case .compactionStart = $0.kind { true } else { false } }
        guard case .compactionStart(let record)? = start?.kind else { Issue.record("没有压缩开始"); return }
        #expect(record.reason == .manual)
        #expect(after.latestCompactionEnd?.end.failure == nil)
        #expect(checkpoints.count == 1)

        // 落盘:有一行 manual 的压缩开始;重启拼回的账与内存里的一致
        var journaledReasons: [CompactionReason] = []
        for name in Self.files(journal) {
            for case .ledgerRecord(let entry) in try SessionJournal.readLines(journal.directory.appendingPathComponent(name)).map(\.entry) {
                if case .compactionStart(let s) = entry.kind { journaledReasons.append(s.reason) }
            }
        }
        #expect(journaledReasons == [.manual])
        let restarted = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)

        await flow.run(typed: "第三句")
        let next = try #require(model.requests.last)
        guard case .user(let first)? = next.items.first else { Issue.record("请求开头不是检查点"); return }
        #expect(first == CheckpointTemplate.render(Self.goodDraft))
    }

    @Test("账太短:没东西可压,账不动、不写会话记录")
    func nothingToCompact() async throws {
        let journal = tempLedgerJournal("manual-nothing")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal,
                                  compactor: Self.compaction())
        #expect(await flow.compact() == .nothingToCompact)  // 空账
        await flow.run(typed: "你好")
        let ledger = flow.lastLog
        let files = Self.files(journal)
        #expect(await flow.compact() == .nothingToCompact)
        #expect(flow.lastLog == ledger)
        #expect(Self.files(journal) == files)
    }

    @Test("主 Agent 在跑时不压:返回 busy,账不动")
    func busyWhileRunning() async throws {
        let journal = tempLedgerJournal("manual-busy")
        let model = ControlledModel([ControlledModel.say("好")], holding: [1])
        let flow = makeMainRunner(model, journal: journal, compactor: Self.compaction())
        flow.receive(.person(id: "typed:做着", source: .text, transcript: "做着"))
        await model.waitForRequests(1)
        #expect(await flow.compact() == .busy)
        model.release(1)
        await flow.settle()
        #expect(flow.lastLog?.latestCompactionEnd == nil)
    }

    @Test("摘要失败:返回失败原因,账上记开始与带原因的结束(同自动压缩)")
    func summaryFailure() async throws {
        let journal = tempLedgerJournal("manual-fail")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal,
                                  compactor: Self.compaction(draft: ""))
        await flow.run(typed: "第一句" + Self.long)
        await flow.run(typed: "第二句" + Self.long)
        guard case .failed(let why) = await flow.compact() else { Issue.record("应当失败"); return }
        #expect(why == "输出为空")
        #expect(flow.lastLog?.latestCompactionEnd?.end.failure == "输出为空")
        let restarted = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)
    }

    @Test("压缩记录写不进会话记录:不算压完,内存里的账不动")
    func writeFailureKeepsLedger() async throws {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("vela-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)  // 记录目录落在一个普通文件下面:一行也写不进
        let journal = SessionJournal(directory: blocker.appendingPathComponent("sessions"))
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal,
                                  compactor: Self.compaction())
        await flow.run(typed: "第一句" + Self.long)
        await flow.run(typed: "第二句" + Self.long)
        let before = flow.lastLog
        var checkpoints: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { checkpoints.append($0) }
        let session = flow.lastSessionID
        #expect(await flow.compact() == .notSaved)
        #expect(flow.lastLog == before)
        #expect(flow.lastSessionID == session)
        #expect(checkpoints.isEmpty)  // 没写进记录的检查点不报给记忆
    }

    /// 每问一次走一秒的时钟:文件名按发号时刻排序,同一秒发的号会被当成一组一起读,看不出文件序倒挂
    final class TickingClock: @unchecked Sendable {
        private let lock = NSLock()
        private var tick = 0
        func now() -> Date { lock.withLock { tick += 1; return Date(timeIntervalSince1970: 1_700_000_000 + Double(tick)) } }
    }

    @Test("压缩期间来的一句排在压缩之后:文件序与先后一致,重启拼回的账与内存里的一致")
    func inputDuringCompactionSurvivesRestart() async throws {
        let clock = TickingClock()
        let journal = SessionJournal(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-manual-order-\(UUID().uuidString)"), now: { clock.now() })
        let summarizer = ControlledModel([AssistantMessage(text: Self.goodDraft)], holding: [1])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 10_000)),
                                           model: summarizer, modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, compactor: compaction)
        await flow.run(typed: "第一句" + Self.long)
        await flow.run(typed: "第二句" + Self.long)

        let work = Task { await flow.compact() }
        await summarizer.waitForRequests(1)
        flow.receive(.person(id: "typed:第三句", source: .text, transcript: "第三句"))
        summarizer.release(1)
        #expect(await TestWaits.value(work) == .done)  // 实现退化、压缩不收尾时当场报红,而不是挂死
        await flow.settle()
        #expect(flow.lastLog?.items.last == .assistant(AssistantMessage(text: "好")))
        let restarted = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)
    }

    @Test("压缩中停止(Esc):摘要请求随之取消,返回 cancelled,账、记录、检查点都不动;忙闲随之报出;之后再压照常")
    func stopCancelsCompaction() async throws {
        let journal = tempLedgerJournal("manual-cancel")
        let summarizer = ControlledModel([AssistantMessage(text: Self.goodDraft)], holding: [1])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 10_000)),
                                           model: summarizer, modelName: "cheap")
        let flow = makeMainRunner(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, compactor: compaction)
        var checkpoints: [CheckpointRecord] = []
        flow.onCheckpointRecorded = { checkpoints.append($0) }
        var compacting: [Bool] = []
        flow.onCompactingChanged = { compacting.append($0) }
        await flow.run(typed: "第一句" + Self.long)
        await flow.run(typed: "第二句" + Self.long)
        let before = flow.lastLog
        let files = Self.files(journal)

        let work = Task { await flow.compact() }
        await summarizer.waitForRequests(1)
        #expect(flow.isCompacting)
        flow.stop()
        #expect(await TestWaits.value(work) == .cancelled)  // 实现退化、压缩不收尾时当场报红,而不是挂死
        #expect(!flow.isCompacting)
        #expect(compacting == [true, false])
        #expect(flow.lastLog == before)
        #expect(flow.summaryFailures == 0)
        #expect(Self.files(journal) == files)
        #expect(checkpoints.isEmpty)

        #expect(await flow.compact() == .done)  // 第二次请求不挂住
        #expect(checkpoints.count == 1)
    }
}
