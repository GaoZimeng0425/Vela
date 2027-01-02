import SessionCore
import Testing
@testable import AgentCore

/// 工具用到才加载(ADR-0026 第 23 节):请求开头不动,加载过的接在后面
@Suite("ToolLoading")
struct ToolLoadingTests {
    private func run(_ beats: [ScriptedBeat], tools names: [String], in session: SessionLog, say text: String) async throws -> [ModelRequest] {
        let model = ScriptedLoopModel(beats)
        let tools = OnDemandTools(inner: ScriptedTools(specs: names, calm: Set(names)), resident: ["look"], isOn: { true })
        let parts = [SystemPromptPart(name: AgentLoop.systemPromptPartName, text: "你是助手。"),
                     SystemPromptPart(name: "工具目录", text: ToolLoading.catalog(of: tools.specs))]
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, systemParts: parts)
        _ = try await loop.run(session, opening: [OpeningInput(id: nil, text: text)])
        return model.requests
    }

    private func load(_ names: String) -> ScriptedBeat {
        ScriptedBeat(reply: AgentCore.AssistantMessage(text: "", calls: [ToolCall(id: "f", name: ToolLoading.toolName, args: ["names": names])]))
    }

    @Test("加载之后下一次请求就带上,接在最后;下一轮还在;系统提示词与常驻工具一个字不动")
    func loadsIntoTheTail() async throws {
        let session = try makeSession()
        let names = ["look", "calendar_events", "mcp__pulse__clean"]
        let first = try await run([load("calendar_events"), .call("c", "calendar_events"), .say("好")], tools: names, in: session, say: "明天有什么")
        #expect(first.map { $0.tools.map(\.name) } == [
            ["find_tools", "look"], ["find_tools", "look", "calendar_events"], ["find_tools", "look", "calendar_events"],
        ])
        #expect(first[0].system.contains("- mcp__pulse__clean"))
        #expect(first.allSatisfy { $0.sessionID == session.id })

        // MCP 断开、又多了一个插件工具:开头照旧,只在历史里追加新的目录
        let second = try await run([.say("好")], tools: ["look", "calendar_events", "send_event"], in: session, say: "再看看")
        let sent = try #require(second.first)
        #expect(sent.tools.map(\.name) == ["find_tools", "look", "calendar_events"])
        #expect(sent.system == first[0].system)
        #expect(sent.items.contains { if case .user(let text) = $0 { text.contains("- send_event") } else { false } })

        // 加载过的工具自己没了:清单里不再带它,开头仍不动
        let third = try await run([.say("好")], tools: ["look", "send_event"], in: session, say: "还在吗")
        #expect(third.first?.tools.map(\.name) == ["find_tools", "look"])
        #expect(third.first?.system == first[0].system)
    }

    @Test("名字对不上就按关键词找;找不到如实说;接口不支持时目录一次给全")
    func searches() async throws {
        let inner = ScriptedTools(specs: ["look", "todo_add", "todo_list"])
        let tools = OnDemandTools(inner: inner, resident: ["look"], isOn: { true })
        func find(_ names: String) async throws -> ToolResult {
            try await tools.execute(ToolCall(id: "f", name: ToolLoading.toolName, args: ["names": names]))
        }
        #expect(ToolLoading.names(in: try await find("todo")) == ["todo_add", "todo_list"])
        #expect(ToolLoading.names(in: try await find("todo_list,没有的")) == ["todo_list"])
        #expect(try await find("没有的").ok == false)
        #expect(OnDemandTools(inner: inner, resident: ["look"], isOn: { false }).specs == inner.specs)
    }
}
