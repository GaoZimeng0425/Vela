import Foundation
import Testing
import AgentCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 任务卡上的用量一行(ADR-0026 第 3 节):写法、数据从看板到卡、每一步那条回复的用量从会话记录读。
/// 运行器还不会真有用量(二·丙的事),这里的卡与记录都是构造的;端到端留给那一批
@MainActor
@Suite("任务卡的用量一行", .timeLimit(.minutes(1)))
struct TaskCardUsageTests {
    // MARK: - 写法

    @Test("写法:token 输入 28K(缓存 72%)· 输出 3K;数目是 TokenCount.short,占比取整到百分数")
    func usageLineText() {
        #expect(TaskUsageLine.text(TaskTokenUsage(input: 28_000, output: 3_000, cachedInput: 20_160, total: 31_000))
                == "token 输入 28K(缓存 72%)· 输出 3K")
        // 没回报缓存不写括号
        #expect(TaskUsageLine.text(TaskTokenUsage(input: 28_000, output: 3_000, total: 31_000))
                == "token 输入 28K· 输出 3K")
        // 占比四舍五入:73.2% → 73
        #expect(TaskUsageLine.text(TaskTokenUsage(input: 28_000, output: 3_000, cachedInput: 20_500, total: 31_500))
                == "token 输入 28K(缓存 73%)· 输出 3K")
        // 数目的刻度:K / M,不到一千原样
        #expect(TaskUsageLine.text(TaskTokenUsage(input: 2_800, output: 500, cachedInput: 2_000, total: 3_300))
                == "token 输入 2.8K(缓存 71%)· 输出 500")
        #expect(TaskUsageLine.text(TaskTokenUsage(input: 1_000_000, output: 128_000, cachedInput: 1_000_000, total: 1_128_000))
                == "token 输入 1M(缓存 100%)· 输出 128K")
        // 输入为 0:占比除不出来,不写括号
        #expect(TaskUsageLine.text(TaskTokenUsage(input: 0, output: 3, cachedInput: 0, total: 3))
                == "token 输入 0· 输出 3")
    }

    @Test("会话记录的中立用量换成看板的形状:字段同形,没回报的可选项为 nil")
    func tokenUsageConversion() {
        #expect(TaskTokenUsage(TokenUsage(input: 120, output: 30, cachedInput: 80, reasoningOutput: 12, total: 150))
                == TaskTokenUsage(input: 120, output: 30, cachedInput: 80, reasoningOutput: 12, total: 150))
        let bare = TaskTokenUsage(TokenUsage(input: 5, output: 2))
        #expect(bare.cachedInput == nil && bare.reasoningOutput == nil && bare.total == 7)
    }

    // MARK: - 数据从看板到卡

    @Test("用量记进源:卡带了就记,没带(旧任务、接口没回报)就没有")
    func feedTracksCards() {
        let feed = TaskUsageFeed()
        var withUsage = TaskCard(taskID: "t-1", kind: "desktop", instruction: "干", column: .completed, dispatchedAt: nil)
        withUsage.usage = TaskTokenUsage(input: 120, output: 30)
        feed.track(withUsage)
        #expect(feed.usageByTask["t-1"] == TaskTokenUsage(input: 120, output: 30))
        var noUsage = TaskCard(taskID: "t-2", kind: "desktop", instruction: "干", column: .running, dispatchedAt: nil)
        noUsage.usage = nil
        feed.track(noUsage)
        #expect(feed.usageByTask["t-2"] == nil)
        // 结果事件换了数:以后来的为准
        withUsage.usage = TaskTokenUsage(input: 1, output: 1)
        feed.track(withUsage)
        #expect(feed.usageByTask["t-1"] == TaskTokenUsage(input: 1, output: 1))
    }

    private func event(_ seq: Int, _ type: String, _ subject: String, source: String, body: String) -> TaskBoardEvent {
        TaskBoardEvent(seq: seq, type: type, subject: subject, source: source, recordedAt: Double(seq), body: Data(body.utf8))
    }

    @Test("桥转交看板的卡时把用量另记一份(卡的那一行读它);自己一份源,不碰共享的那份")
    func bridgeTracksUsage() {
        let board = TaskLedger()
        try? board.apply(event(1, "task.desktop", "t-1", source: "main", body: #"{"instruction":"干"}"#))
        try? board.apply(event(2, "task.completed", "t-1", source: "desktop",
                              body: #"{"conclusion":"好","usage":{"input":28000,"output":3000,"cachedInput":20160,"total":31000}}"#))
        try? board.apply(event(3, "task.desktop", "t-2", source: "main", body: #"{"instruction":"旧任务"}"#))
        try? board.apply(event(4, "task.completed", "t-2", source: "desktop", body: #"{"conclusion":"没报用量"}"#))
        let feed = ChatFeed()
        let usage = TaskUsageFeed()
        let bridge = TaskFeedBridge(feed: feed, usage: usage)
        bridge.start(board: board)
        #expect(usage.usageByTask["t-1"] == TaskTokenUsage(input: 28_000, output: 3_000, cachedInput: 20_160, total: 31_000))
        #expect(usage.usageByTask["t-2"] == nil)
        #expect(feed.tasks["t-1"]?.stage == .completed)
        bridge.stop()
    }

    // MARK: - 每一步那条回复的用量

    /// 造一份会话记录:id 用合法写法(UTC yyyyMMdd-HHmmss + 6 位小写十六进制),行用与写记录同一套编码
    private func journal(_ id: String, lines: [JournalEntry]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vela-step-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = SessionJournal(directory: directory).fileURL(for: id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let text = lines.enumerated().map { index, entry in
            String(decoding: try! encoder.encode(JournalLine(sessionId: id, seq: index + 1,
                                                             timestamp: Date(timeIntervalSince1970: 0), entry: entry, timing: nil)),
                   as: UTF8.self)
        }.joined(separator: "\n")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return directory
    }

    private func assistant(_ callID: String, usage: TokenUsage?, mark: ModelViewMark? = nil) -> JournalEntry {
        .item(ItemRecord(item: .assistant(AssistantMessage(text: "", calls: [ToolCall(id: callID, name: "look", args: [:])])),
                         ledgerSeq: 5, mark: mark, usage: usage))
    }

    private let usage = TokenUsage(input: 120, output: 30, cachedInput: 80, total: 150)

    @Test("每步用量按调用 id 对到那条回复;工具结果行带同一个 id,不算数")
    func readsStepUsage() throws {
        let id = "20261212-140310-a1b2c3"
        let directory = try journal(id, lines: [
            .item(ItemRecord(item: .user("看一眼"), ledgerSeq: 1)),
            assistant("c1", usage: usage),
            .item(ItemRecord(item: .toolResult(callID: "c1", name: "look", result: .success("屏幕")), ledgerSeq: 6)),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = TaskStepUsageReader(directory: directory)
        #expect(reader.read(id, callID: "c1") == TaskTokenUsage(usage))
        #expect(reader.read(id, callID: "别的调用") == nil)
    }

    @Test("读不出为 nil:会话记录 id 写法不对、文件不在、回复被压缩改写过、用量没回报")
    func unreadableStepsAreNil() throws {
        let id = "20261212-140310-a1b2c3"
        let directory = try journal(id, lines: [
            assistant("c1", usage: nil),  // 没回报
            assistant("c2", usage: usage, mark: .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 1)),  // 压缩改写过的
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = TaskStepUsageReader(directory: directory)
        #expect(reader.read(id, callID: "c1") == nil)
        #expect(reader.read(id, callID: "c2") == nil)  // 只认原样追加的条目
        #expect(reader.read("坏掉的 id", callID: "c1") == nil)  // id 写法不对,连文件都不去拼
        #expect(reader.read("20261212-140310-ffffff", callID: "c1") == nil)  // 合法写法,文件不在
    }

    @Test("没接组装根时的默认:每步用量读应用的会话记录目录,坏 id 到不了盘上;inert 是空的")
    func defaultWiring() async {
        let actions = ChatTaskActions(approvals: nil, stop: nil, stepDetail: { _, _ in nil })
        #expect(await actions.stepUsage("坏掉的 id", "c1") == nil)
        #expect(await ChatTaskActions.inert.stepUsage("坏掉的 id", "c1") == nil)
    }
}
