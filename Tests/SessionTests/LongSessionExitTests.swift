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
        #expect(await flow.startOver())
        #expect(flow.lastLog == nil)
        #expect(Self.notices(feed) == ["已重新开始:之前的对话已归档"])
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
}
