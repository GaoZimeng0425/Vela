import AgentCore
import Foundation
import Session
import Testing
@testable import EventCore
@testable import Plugins
@testable import Vela

/// plugin_status(ADR-0045):agent 自己查得到插件通没通,不再凭「进程在跑」说接好了
@Suite("查插件状态", .serialized, .timeLimit(.minutes(5)))
struct PluginStatusToolTests {
    private func tools(_ fixture: PluginFixture, _ profile: AgentProfile) -> any ToolExecuting {
        fixture.mounting.tools(for: profile, local: CombinedTools([]), caller: .main, handle: { nil })
    }

    private func agent(_ id: String, _ plugins: [String] = []) -> AgentProfile {
        AgentProfile(id: id, summary: id, systemPrompt: "x", plugins: plugins)
    }

    private func status(_ fixture: PluginFixture, plugin: String? = nil) async throws -> ToolResult {
        let call = ToolCall(id: "s", name: EventTools.status, args: plugin.map { ["plugin": $0] } ?? [:])
        return try await tools(fixture, agent("main")).execute(call)
    }

    @Test("没挂给主 Agent 也查得到:在跑、日志、从没收到过;真的来了一件才说收到过")
    func neverReceivedIsSaidPlainly() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store)
        let fixture = try await PluginFixture(store: store)
        #expect(tools(fixture, agent("main")).specs.isEmpty)
        try fixture.install(script: "echo booting; cat > /dev/null")
        _ = await fixture.mounting.reload()
        #expect(tools(fixture, agent("main")).specs.map(\.name) == [EventTools.status])
        #expect(tools(fixture, agent("desktop")).specs.isEmpty)
        var text = try await status(fixture).detail
        for _ in 0..<200 where !text.contains("booting") {
            try await Task.sleep(for: .milliseconds(50))
            text = try await status(fixture).detail
        }
        #expect(text.contains(#""state":"launched","verdict":"never_received""#) && !text.contains("last_received"), "\(text)")

        _ = await hub.submit(SourceEvent(id: "1", type: "plugin.folder-watch", summary: "", body: .object([:])), from: "plugin")
        _ = await hub.submit(SourceEvent(id: "2", type: "plugin.other", summary: "", body: .object([:])), from: "plugin")
        text = try await status(fixture, plugin: "folder-watch").detail
        #expect(text.contains(#""verdict":"received""#) && text.contains(#""received_24h":1"#) && text.contains(#""last_received":""#), "\(text)")
        #expect(try await !status(fixture, plugin: "nope").ok)
        await fixture.finish()
    }

    @Test("缺参数的写出缺哪几个")
    func missingParameters() async throws {
        let fixture = try await PluginFixture()
        try fixture.install(script: "cat > /dev/null", top: #""userConfig":{"token":{"type":"string","title":"t","description":"d","required":true}},"#)
        _ = await fixture.mounting.reload()
        let text = try await status(fixture).detail
        #expect(text.contains(#""missing_parameters":["#) && text.contains(#""verdict":"not_running""#), "\(text)")
        await fixture.finish()
    }
}
