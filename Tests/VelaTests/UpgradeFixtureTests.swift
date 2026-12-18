import Foundation
import Testing
@testable import AgentCore
@testable import Session
import StatusSurface
@testable import TaskBoard
@testable import Vela

/// 升级夹具:旧 AgentFlow 时期写下的主链记录(有 click / type_text 的调用与结果、带屏幕观察,
/// 一段中途退出卡在一个调用上)经转换器(`SessionUpgrade`)落成新格式的会话,接回主 Agent 跑一轮(ADR-0033 第 6、8 节)。
/// 旧格式的写入口子退役了,夹具直接写旧格式 JSONL(与转换器测试同一套 Codable 类型)
@MainActor
@Suite("升级夹具", .timeLimit(.minutes(1)))
struct UpgradeFixtureTests {
    typealias Model = WorkerAgentPoolTests.Model

    /// 按 AgentFlow 时期的写法记两场(旧格式:一段一个文件,续段用 continuation 接)。
    /// 与原夹具的两点出入(其余原样),都因转换器的核对比旧拼账严:
    /// - 条目带账序号、回复带模型名:转换器的幸存观察按账序号对、种子的回复要模型来源(没有就核对不过,见报告);
    /// - 中途退出的是前一段(卡在 call_0 上,重启后在接续段开头补记「已取消」),接续段做完:
    ///   原夹具的「链尾卡在调用上」(做完的段 + 接续段结束在悬空调用上)转换核对过不过,见报告里另报的那条。
    private func writeLegacyChain(_ root: URL) throws {
        let first = "20261218-100000-aaaaaa"
        let second = "20261218-100100-bbbbbb"
        var clock = 0.0
        func line(_ id: String, _ seq: Int, _ entry: JournalEntry) -> JournalLine {
            clock += 1
            return JournalLine(sessionId: id, seq: seq, timestamp: Date(timeIntervalSince1970: clock), entry: entry, timing: nil)
        }
        func item(_ id: String, _ ledgerSeq: Int, _ entry: ConversationItem, model: String? = nil) -> JournalLine {
            line(id, ledgerSeq, .item(ItemRecord(item: entry, model: model, ledgerSeq: ledgerSeq)))
        }
        // 前一段:说到一半进程退出,卡在 call_0 上(没有结果行、没有收尾行)
        var firstLines = [line(first, 0, .sessionStart(.init(kind: .agent)))]
        for (ledgerSeq, entry): (Int, ConversationItem) in [
            (1, .user("用户说:「打开备忘录写个标题」")),
            (2, .observation(Observation(text: "前台:Finder\n[AX] 窗口「桌面」", capturedAt: 1))),
            (3, .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "call_0", name: "click", args: ["x": "120", "y": "48"])]))),
        ] {
            firstLines.append(item(first, ledgerSeq, entry, model: "glm-4"))
        }
        try Self.writeSession(root, id: first, lines: firstLines)
        // 接续段:重启后开头补记上一段悬空调用的「已取消」结果(错位记在第一条 user 之前,属上一轮),接着做完
        var secondLines = [line(second, 0, .sessionStart(.init(kind: .agent))),
                            line(second, 1, .continuation(.init(from: first, ledgerItems: 3))),
                            item(second, 4, .toolResult(callID: "call_0", name: "click",
                                                        result: .failure("已取消:会话中途退出")), model: "glm-4")]
        for (ledgerSeq, entry): (Int, ConversationItem) in [
            (5, .observation(Observation(text: "前台:备忘录\n[AX] 文本区", capturedAt: 2))),
            (6, .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "call_1", name: "type_text", args: ["text": "周会纪要"])]))),
            (7, .toolResult(callID: "call_1", name: "type_text", result: .success("已输入"))),
            (8, .assistant(AssistantMessage(text: "写好了", calls: []))),
            (9, .user("用户说:「再加一行」")),
        ] {
            secondLines.append(item(second, ledgerSeq, entry, model: "glm-4"))
        }
        // 接续段里调用 id 重新起算(旧账按段编号);整条链折成一场会话后,id 在一场里不能再重:改名 call_2
        let lastReply = AssistantMessage(text: "", calls: [ToolCall(id: "call_2", name: "type_text", args: ["text": "第二行"])])
        secondLines.append(item(second, 10, .assistant(lastReply), model: "glm-4"))
        secondLines.append(item(second, 11, .toolResult(callID: "call_2", name: "type_text", result: .success("已输入")), model: "glm-4"))
        secondLines.append(line(second, secondLines.count, .sessionEnd(.init(outcome: .done, totalMs: 1))))
        try Self.writeSession(root, id: second, lines: secondLines)
    }

    private static func writeSession(_ root: URL, id: String, lines: [JournalLine]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = Data()
        for json in lines {
            data += try encoder.encode(json)
            data.append(0x0A)
        }
        try data.write(to: root.appendingPathComponent("\(id).jsonl"))
    }

    @Test("旧格式主链转换后跑一轮:请求发得出、视图里调用都有结果、工具只有三个;调旧工具名当场得到失败结果")
    func legacyChainRunsOnNewMainAgent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-upgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeLegacyChain(dir)
        // 与组装根同样的次序:先转换旧记录,再建会话核心、接回上一场对话
        let report = try await SessionUpgrade.run(journalRoot: dir)
        #expect(report.succeeded)
        let sessions = try AgentSessions(root: dir) { _ in }
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let model = Model([Self.call("call_x", "click", ["x": "1", "y": "2"]), WorkerAgentPoolTests.say("好")])
        let main = MainAgentRunner(model: model, tools: tools, status: AgentAssemblyTests.Panel(), sessions: sessions,
                                   modelName: "glm", feed: ChatFeed())
        await main.recover()
        main.receive(.person(id: "event:1", source: .text, transcript: "接着做"))
        await main.settle()

        #expect(model.requests.count == 2)
        let first = try #require(model.requests.first)
        #expect(Set(first.tools.map(\.name)) == [TaskDispatchReceipt.toolName, MainAgentTools.stopToolName,
                                                  MainAgentTools.searchToolName, MainAgentTools.saveToolName])
        for request in model.requests { Self.expectPaired(request.items) }
        // 旧记录确实进了视图(不是空账)
        #expect(first.items.contains { if case .toolResult(_, "click", _) = $0 { true } else { false } })
        let last = try #require(model.requests.last)
        let clickResult = last.items.compactMap { item -> ToolResult? in
            if case .toolResult("call_x", _, let result) = item { result } else { nil }
        }.first
        #expect(clickResult?.ok == false)
        #expect(clickResult?.detail.contains("没有 click 这个工具") == true)
    }

    private static func call(_ id: String, _ name: String, _ args: [String: String]) -> AssistantMessage {
        AssistantMessage(text: "", calls: [ToolCall(id: id, name: name, args: args)])
    }

    /// 模型视图合法:每个调用后面紧跟它的结果(按位置配对),没有孤立的结果
    private static func expectPaired(_ items: [ConversationItem]) {
        var index = 0
        while index < items.count {
            if case .assistant(let message) = items[index], !message.calls.isEmpty {
                let following = items[(index + 1)...].prefix { if case .toolResult = $0 { true } else { false } }
                let answered = following.compactMap { item -> String? in
                    if case .toolResult(let id, _, _) = item { id } else { nil }
                }
                #expect(answered == message.calls.map(\.id), "第 \(index) 条回复的调用没有紧跟的结果")
                index += 1 + following.count
                continue
            }
            if case .toolResult(let id, _, _) = items[index] { Issue.record("孤立的工具结果 \(id)") }
            index += 1
        }
    }
}
