import Foundation
import Testing
import AgentCore
@testable import Session

/// 长期会话的出口(ADR-0024 4.3 第 7 条、4.8 第 7 条):摘要连续失败提示用户;「重新开始」归档旧账、另起一本。
@MainActor
@Suite("长期会话·出口")
struct LongSessionExitTests {
    private static func makeFlow(_ model: LedgerScriptedModel, journal: SessionJournal, feed: ChatFeed = ChatFeed(),
                                 compactor: any Compacting = NoCompaction()) -> AgentFlow {
        AgentFlow(transcriber: LedgerSilentTranscriber(), model: model, tools: LedgerQuickTools(), sensors: LedgerQuietSensor(),
                  status: LedgerSilentPanel(), journal: journal, modelName: "glm", feed: feed, compactor: compactor)
    }

    private static func notices(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .notice(let text) = $0.kind { return text } else { return nil } }
    }

    @Test("摘要每次运行都失败:连续第 3 次时消息列表里提示一次;重启后接着数")
    func repeatedSummaryFailureNotifies() async throws {
        let journal = tempLedgerJournal("summary-fail")
        let feed = ChatFeed()
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 3_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: "")]))
        let flow = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, feed: feed, compactor: compaction)
        let long = String(repeating: "话", count: 1_200)
        var failures = 0
        for n in 1...8 {
            await flow.run(typed: "第\(n)句" + long)
            failures = AgentFlow.trailingSummaryFailures(try #require(flow.lastLog))
            // 到阈值之前不提示;到了之后只提示过一次(只在正好到阈值那一次)
            let shown = Self.notices(feed).filter { $0.contains("没能整理成检查点") }.count
            #expect(shown == (failures >= 3 ? 1 : 0), "第 \(n) 次运行,连续失败 \(failures)")
        }
        #expect(failures >= 4)
        #expect(flow.summaryFailures == failures)
        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, compactor: compaction)
        #expect(restarted.summaryFailures == failures)
    }

    @Test("启动回填只上屏最近 200 条;后台拼账交来的账在第一次运行开头装进来")
    func seedLimitAndBackgroundRestore() async throws {
        let feed = ChatFeed()
        feed.seed(Conversation(items: (1...300).map { .user("用户说:「第\($0)句」") }))
        #expect(feed.messages.count == ChatFeed.seedMessageLimit)
        #expect(feed.messages.last?.kind == .user("第300句", .voice))

        let journal = tempLedgerJournal("background-restore")
        _ = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
            .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「旧的事」"), .append))),
        ])
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = AgentFlow(transcriber: LedgerSilentTranscriber(), model: model, tools: LedgerQuickTools(),
                             sensors: LedgerQuietSensor(), status: LedgerSilentPanel(), journal: journal,
                             restoring: Task.detached { journal.restoreLedger() })
        await flow.run(typed: "新的事")
        #expect(model.requests.first?.items.first == .user("用户说:「旧的事」"))
        #expect(flow.lastLog?.entries.first?.seq == 1)
    }

    @Test("重新开始:旧账归档(文件还在、不在主链上),新的一轮从空账开始;重启读到的是新账")
    func startOverArchivesLedger() async throws {
        let journal = tempLedgerJournal("start-over")
        let feed = ChatFeed()
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = Self.makeFlow(model, journal: journal, feed: feed)
        await flow.run(typed: "旧的事")
        let oldFiles = try FileManager.default.contentsOfDirectory(atPath: journal.directory.path).filter { $0.hasSuffix(".jsonl") }
        #expect(await flow.startOver() == .done)
        #expect(flow.lastLog == nil)
        #expect(Self.notices(feed) == ["已重新开始:旧的归档,照常保留 30 天"])
        // 什么也没说就重启:读到的是空的新账,不是旧账
        let idle = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(idle.lastLog?.items.isEmpty == true)

        await flow.run(typed: "新的事")
        let first = try #require(model.requests.last)
        #expect(first.items.first == .user("用户说:「新的事」"))
        #expect(!first.items.contains(.user("用户说:「旧的事」")))
        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)
        #expect(restarted.lastLog?.entries.first?.seq == 1)
        for name in oldFiles { #expect(FileManager.default.fileExists(atPath: journal.directory.appendingPathComponent(name).path)) }
    }

    @Test("重新开始经协调器排成一场会话:让出之后打的字排在它之后,接的是新账;进行中再点不开")
    func startOverSerializedWithTypedRun() async throws {
        let journal = tempLedgerJournal("start-over-race")
        let feed = ChatFeed()
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = Self.makeFlow(model, journal: journal, feed: feed)
        await flow.run(typed: "旧的事")
        let coordinator = SessionCoordinator(dictation: flow, agent: flow)
        var outcome: AgentFlow.StartOverOutcome?
        #expect(coordinator.runWhenIdle { outcome = await flow.startOver() })
        await Task.yield()
        #expect(!coordinator.runWhenIdle {})  // 进行中:不开第二场
        coordinator.runTyped(steer: { flow.steer(typed: "新的事") }, { await flow.run(typed: "新的事") })
        await coordinator.waitForIdle()
        #expect(outcome == .done)
        let request = try #require(model.requests.last)
        #expect(request.items.first == .user("用户说:「新的事」"))
        #expect(!request.items.contains(.user("用户说:「旧的事」")))
        let restarted = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal)
        #expect(restarted.lastLog == flow.lastLog)
        #expect(restarted.lastLog?.items.first == .user("用户说:「新的事」"))
    }

    @Test("拼账还没装好时两处同时等:都等到装好才往下走(不会有一处先清任务、另一处拿到空账)")
    func concurrentWaitersShareRestore() async throws {
        let journal = tempLedgerJournal("restore-waiters")
        _ = await writeAgentSession(journal, id: "20200101-100000-aaaaaa", [
            .ledger(LedgerEntry(seq: 1, kind: .item(.user("用户说:「旧的事」"), .append))),
        ])
        let (gate, open) = AsyncStream<Void>.makeStream()
        let flow = AgentFlow(transcriber: LedgerSilentTranscriber(), model: LedgerScriptedModel([AssistantMessage(text: "好")]),
                             tools: LedgerQuickTools(), sensors: LedgerQuietSensor(), status: LedgerSilentPanel(), journal: journal,
                             restoring: Task.detached {
                                 for await _ in gate { break }
                                 return journal.restoreLedger()
                             })
        let first = Task { @MainActor in await flow.awaitRestore(); return flow.lastLog?.entries.first?.seq }
        let second = Task { @MainActor in await flow.awaitRestore(); return flow.lastLog?.entries.first?.seq }
        await Task.yield()
        open.yield()
        open.finish()
        #expect(await first.value == 1)
        #expect(await second.value == 1)
    }

    @Test("新账第一段写不进会话记录:不重新开始,账与界面都不清,提示用户")
    func startOverWriteFailureKeepsLedger() async throws {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("vela-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)  // 记录目录落在一个普通文件下面:建不了目录,一行也写不进
        let journal = SessionJournal(directory: blocker.appendingPathComponent("sessions"))
        let feed = ChatFeed()
        let flow = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), journal: journal, feed: feed)
        await flow.run(typed: "旧的事")
        let before = feed.messages.count
        #expect(await flow.startOver() == .notSaved)
        #expect(flow.lastLog?.items.first == .user("用户说:「旧的事」"))
        #expect(feed.messages.count == before + 1)
        #expect(Self.notices(feed).last == "没能写入会话记录,没有重新开始:对话照旧接着")
    }
}
