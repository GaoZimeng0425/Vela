import Foundation
import Testing
@testable import AgentCore
@testable import Session
import StatusSurface
@testable import TaskBoard
@testable import Vela

/// 升级夹具:旧 AgentFlow 时期写下的主链记录(没有账序号;有 click / type_text 的调用与结果、带屏幕观察,
/// 末段中途退出卡在一个调用上)拼账后交给新的主 Agent 跑一轮
@MainActor
@Suite("升级夹具", .timeLimit(.minutes(1)))
struct UpgradeFixtureTests {
    typealias Model = WorkerAgentPoolTests.Model

    private static func call(_ id: String, _ name: String, _ args: [String: String]) -> AssistantMessage {
        AssistantMessage(text: "", calls: [ToolCall(id: id, name: name, args: args)])
    }

    /// 按 AgentFlow 时期的写法记两场:一场做完,一场接着它、中途退出
    private func writeLegacyChain(_ journal: SessionJournal) async {
        let first = await journal.open(.init(kind: .agent))
        for item: ConversationItem in [
            .user("用户说:「打开备忘录写个标题」"),
            .observation(Observation(text: "前台:Finder\n[AX] 窗口「桌面」", capturedAt: 1)),
            .assistant(Self.call("call_0", "click", ["x": "120", "y": "48"])),
            .toolResult(callID: "call_0", name: "click", result: .success("已点击")),
            .observation(Observation(text: "前台:备忘录\n[AX] 文本区", capturedAt: 2)),
            .assistant(Self.call("call_1", "type_text", ["text": "周会纪要"])),
            .toolResult(callID: "call_1", name: "type_text", result: .success("已输入")),
            .assistant(AssistantMessage(text: "写好了", calls: [])),
        ] {
            await first.record(.item(.init(item: item)))
        }
        await first.record(.sessionEnd(.init(outcome: .done, totalMs: 1)))
        let second = await journal.open(.init(kind: .agent))
        await second.record(.continuation(.init(from: first.id, ledgerItems: 8)))
        await second.record(.item(.init(item: .user("用户说:「再加一行」"))))
        await second.record(.item(.init(item: .assistant(Self.call("call_0", "type_text", ["text": "第二行"])))))
    }

    @Test("旧格式主链拼账后跑一轮:请求发得出、视图里调用都有结果、工具只有三个;调旧工具名当场得到失败结果")
    func legacyChainRunsOnNewMainAgent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-upgrade-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = SessionJournal(directory: dir)
        await writeLegacyChain(journal)
        // 与组装根同样的拼账方式
        let restoring = Task.detached { () -> RestoredLedger? in
            journal.loadMainLedger().map { journal.restoreLedger(from: $0) }
        }
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let model = Model([Self.call("call_x", "click", ["x": "1", "y": "2"]), WorkerAgentPoolTests.say("好")])
        let main = MainAgentRunner(model: model, tools: tools, status: AgentAssemblyTests.Panel(), journal: journal,
                                   modelName: "glm", feed: ChatFeed(), restoring: restoring)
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
