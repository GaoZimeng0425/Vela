import Foundation
import Testing
import AgentCore
@testable import Provider

/// 状态块尾置渲染(前缀缓存友好):runtimeContext 渲染为最后一条消息,绝不进 system。
@Suite("状态块尾置渲染", .timeLimit(.minutes(1)))
struct RuntimeContextRenderTests {
    @Test("runtimeContext 渲染为最后一条 system 消息;nil 不追加")
    func tailRender() {
        let msgs = OpenAICompatibleClient.messages(system: "S", items: [.user("你好")],
                                                    runtimeContext: "<vela:ctx>x</vela:ctx>")
        #expect(msgs.count == 3)
        #expect(msgs.first?["role"] as? String == "system")
        #expect(msgs.first?["content"] as? String == "S")
        #expect(msgs.last?["role"] as? String == "system")
        #expect(msgs.last?["content"] as? String == "<vela:ctx>x</vela:ctx>")

        let bare = OpenAICompatibleClient.messages(system: "S", items: [.user("你好")])
        #expect(bare.count == 2)
    }
}
