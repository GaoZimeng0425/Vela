import AgentCore
import TaskBoard
import Testing
@testable import Vela

/// 主 Agent 的工具清单是手工构造的 ToolSpec,不走 `AgentTool.spec`(ADR-0026 第 14 节末尾的提示):
/// 「不必先看最新屏幕」的声明要在这里也写上,声明漏了循环不会报错,只能靠这里盯着(ADR-0026 第 7 节「谁来声明」)
@MainActor
@Suite("主 Agent 工具的声明", .timeLimit(.minutes(5)))
struct MainAgentToolDeclarationsTests {
    @Test("派活、停止、翻记录、改长期记忆、取 skill:五个声明都是不必先看最新观察;挨个执行(不并行)")
    func mainAgentToolsSkipFreshObservation() {
        var specs = MainAgentTools.specs(kinds: [(id: "desktop", summary: "操作电脑")])
        specs.append(MainAgentTools.loadSkillSpec)
        #expect(specs.count == 5)
        #expect(specs.allSatisfy { !$0.needsFreshObservation })
        #expect(specs.allSatisfy { !$0.runsConcurrently })
        #expect(Set(specs.map(\.name)) == ["dispatch_task", "stop_task", "search_history", "edit_memory", "load_skill"])
    }

    @Test("换能派的活(/reload):声明跟着走,新派活那几条同样不必先看最新观察")
    func replacedKindsKeepDeclarations() {
        let tools = MainAgentTools(kinds: [(id: "desktop", summary: "操作电脑")], board: TaskLedger(), port: nil)
        tools.replaceKinds([(id: "rewrite", summary: "改写文字")])
        #expect(tools.specs.allSatisfy { !$0.needsFreshObservation })
        #expect(tools.specs.allSatisfy { !$0.runsConcurrently })
    }
}
