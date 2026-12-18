import Foundation
import Testing
import AgentCore
@testable import Provider

/// 票 A-2:工具结果回喂模型时带上效果标签(重试语义),一处渲染全工具受益。
@Suite("工具结果效果标签渲染", .timeLimit(.minutes(1)))
struct RenderEffectTagTests {
    @Test("uncertain 的结果:content 尾部带「勿盲目重试」标签")
    func uncertainGetsTag() {
        let items: [ConversationItem] = [
            .assistant(AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "click", args: ["ref": "e1"])])),
            .toolResult(callID: "c1", name: "click", result: ToolResult(effect: .uncertain, detail: "已触发 e1")),
        ]
        let messages = OpenAICompatibleClient.messages(system: "s", items: items)
        let tool = messages.first { $0["role"] as? String == "tool" }
        let content = tool?["content"] as? String ?? ""
        #expect(content.contains("已触发 e1"))
        #expect(content.contains("勿盲目重试"))
    }

    @Test("delivered 带无回执标签;nil(只读/校验失败)不加标签")
    func deliveredTaggedAndNilUntagged() {
        let items: [ConversationItem] = [
            .toolResult(callID: "c1", name: "press_key", result: ToolResult(effect: .delivered, detail: "已按 enter")),
            .toolResult(callID: "c2", name: "list_apps", result: .success("运行中的应用(1):微信")),
        ]
        let messages = OpenAICompatibleClient.messages(system: "s", items: items)
        let tools = messages.filter { $0["role"] as? String == "tool" }
        #expect((tools[0]["content"] as? String ?? "").contains("无回执"))
        #expect((tools[1]["content"] as? String ?? "") == "工具 list_apps 执行成功:运行中的应用(1):微信")
    }
}
