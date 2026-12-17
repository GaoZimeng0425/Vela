import Foundation
import Testing
import AgentCore
@testable import Session

/// 两个运行器把循环的播报改成往事件实例上注册(ADR-0028 第 8 节第 1 步)的验收:只重排、行为不变。
/// 改之前先用旧代码跑这两个固定剧本,把会话记录的文件(去掉场号、时间戳与各项耗时)、消息列表、任务进度录成样本;
/// 之后每跑一遍都与样本逐行对照。重录时设 `VELA_RECORD_JOURNAL_GOLDEN=1`——重录等于换了基准,提交说明里要写明为什么。
@MainActor
@Suite("会话记录:改前改后的对照样本", .timeLimit(.minutes(1)))
struct JournalGoldenTests {
    private static let directory = URL(fileURLWithPath: #filePath)  // Tests/SessionTests/本文件
        .deletingLastPathComponent().appendingPathComponent("Fixtures/JournalGolden")
    private static let recording = ProcessInfo.processInfo.environment["VELA_RECORD_JOURNAL_GOLDEN"] == "1"
    private static let sessionID = #/\d{8}-\d{6}-[0-9a-f]{6}/#

    final class ProgressBox {
        var all: [WorkerTaskProgress] = []
    }

    private func golden(_ name: String, _ actual: [String]) {
        let url = Self.directory.appendingPathComponent("\(name).txt")
        if Self.recording {
            try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: url)
            try? (actual.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let recorded = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(actual == recorded)
    }

    /// 会话目录下所有记录文件的行:去掉场号、时间戳与各项耗时(只有这些每次跑会变),键排序。
    /// 同一秒里开的几场,场号里的随机部分决定文件名的先后,所以按内容给各文件排序,不按文件名
    private static func normalized(_ journal: SessionJournal) throws -> [String] {
        let files = try FileManager.default.contentsOfDirectory(at: journal.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
        let blocks = try files.map { url -> String in
            let body = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line -> String in
                let object = strip(try JSONSerialization.jsonObject(with: Data(line.utf8)))
                let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                return String(decoding: data, as: UTF8.self).replacing(Self.sessionID, with: "<session>")
            }
            return (["file\t<session>"] + body).joined(separator: "\n")
        }
        return blocks.sorted().flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }
    }

    private static func strip(_ value: Any) -> Any {
        // timing 只在排队慢时才写(每次跑的时刻都不同,机器忙的时候才有):同样不算样本的一部分
        let volatile: Set<String> = ["sessionId", "timestamp", "ms", "firstTextMs", "totalMs", "waitMs", "timing"]
        guard var object = value as? [String: Any] else { return value }
        for key in volatile { object[key] = nil }
        return object.mapValues { strip($0) }
    }

    @Test("干活 Agent:两步 + 开工前附上的捎话")
    func worker() async throws {
        let journal = tempLedgerJournal("golden-worker")
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.say("好了")])
        let inbox = AgentInbox()
        inbox.steer(WorkerAgentRunner.noticeMessage(id: "event:9", text: "顺便置顶"))
        let runner = WorkerAgentRunner(profile: .desktop, model: model, tools: FakeWorkerTools(), sensors: BlankScreenSensor(),
                                       approvals: TaskCardApprover(), permissions: PermissionState(), frontmostBundleID: { nil },
                                       landing: { $0 }, journal: journal, modelName: "m", maxSteps: 30)
        let progress = ProgressBox()
        let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "打开备忘录新建一条", triggerSeq: 7, rootSeq: 3)
        let result = await runner.run(task, inbox: inbox, origin: .person) { progress.all.append($0) }
        let lines = ["result\t\(result.outcome) read=\(result.noticesRead) unread=\(result.noticesUnread)"]
            + progress.all.map { "progress\t\($0)".replacing(Self.sessionID, with: "<session>") }
            + (try Self.normalized(journal))
        golden("worker", lines)
    }

    @Test("主 Agent:两轮用户的话,中间转述一条任务结果")
    func main() async throws {
        let journal = tempLedgerJournal("golden-main")
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        let feed = ChatFeed()
        let model = LedgerScriptedModel([
            AssistantMessage(text: "先办", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
            AssistantMessage(text: "第一件办好了"),
            AssistantMessage(text: "收到任务结果"),
            AssistantMessage(text: "第二件也好了"),
        ])
        let main = makeMainRunner(model, journal: journal, feed: feed)
        await main.run(typed: "第一句")
        main.receive(.event(id: "event:2", source: .task, title: "任务 t-1 完成", body: "结论:好了", speaks: false))
        await main.settle()
        await main.run(typed: "第二句")
        let lines = feed.messages.map { "feed\t\($0.kind)" } + (try Self.normalized(journal))
        golden("main", lines)
    }
}
