import AgentCore
import ScreenContext
import Testing
@testable import CommonTools

/// 四个只读工具的两个声明(ADR-0026 第 7 节「谁来声明」):look、read_image、list_apps 不必先看最新观察、
/// 可以并行;find_control 用共享的快照器,不必先看最新观察但不并行。声明经 `AgentTool.spec` 进工具目录,
/// 循环照它编排一步里的调用——声明错了不会报错,只能靠这里盯着
@Suite("只读工具的声明", .timeLimit(.minutes(1)))
struct ToolDeclarationTests {
    private func declared(_ tool: any AgentTool) -> (needsFreshObservation: Bool, runsConcurrently: Bool) {
        (tool.spec.needsFreshObservation, tool.spec.runsConcurrently)
    }

    @Test("look、read_image、list_apps:不必先看最新观察,可并行")
    func readonlyToolsRunTogether() {
        #expect(declared(LookTool(vision: UnusedModel(), screenshot: { nil })) == (false, true))
        #expect(declared(ReadImageTool(vision: UnusedModel())) == (false, true))
        #expect(declared(ListAppsTool()) == (false, true))
    }

    @Test("find_control:不必先看最新观察,但不并行(共享快照器)")
    func findControlRunsAlone() {
        #expect(declared(FindControlTool(find: { _ in ControlSearch(elements: [], truncated: false) })) == (false, false))
    }

    @Test("动作工具仍是默认:要看最新观察、不并行(抽查一个,防扩散)")
    func actionToolsStayDefault() {
        #expect(declared(OpenAppTool()) == (true, false))
    }
}

/// 声明测试里不会真的执行,给它一个占位的模型
private struct UnusedModel: LanguageModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
