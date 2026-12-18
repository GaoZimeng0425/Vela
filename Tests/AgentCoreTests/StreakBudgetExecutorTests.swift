import Foundation
import Testing
@testable import AgentCore

/// 连环同类调用预算(look 空转强制):预算内放行、超额拦截、换工具重置、未配置不限。
@Suite("连环调用预算", .timeLimit(.minutes(1)))
struct StreakBudgetExecutorTests {
    /// 恒成功的内层执行器(测试只关心预算层的放行/拦截)。
    private struct OkInner: ToolExecuting {
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult { .success("已执行 \(call.name)") }
    }

    private func makeExecutor() -> StreakBudgetExecutor {
        StreakBudgetExecutor(inner: OkInner(), budgets: ["look": 2])
    }

    private func call(_ name: String) -> ToolCall { ToolCall(id: "", name: name) }

    @Test("预算内放行:连续 look×2 到达上限仍执行")
    func withinBudget() async throws {
        let executor = makeExecutor()
        #expect(try await executor.execute(call("look")).ok)
        #expect(try await executor.execute(call("look")).ok)
    }

    @Test("超额拦截:第 3 次连环 look 不执行,拦截语指路收口")
    func overBudget() async throws {
        let executor = makeExecutor()
        _ = try await executor.execute(call("look"))
        _ = try await executor.execute(call("look"))
        let blocked = try await executor.execute(call("look"))
        #expect(!blocked.ok)
        #expect(blocked.detail.contains("未执行"))
        #expect(blocked.detail.contains("连续调用 2 次"))
        #expect(blocked.detail.contains("收口"))
        #expect(blocked.effect == .refused)
        #expect(blocked.detail.contains("同样的调用再发还是会被拦"))
        #expect(blocked.detail.contains("先做一个别的动作"))
    }

    @Test("换工具重置:look→click→look→look 全部执行,第三个连环 look 才拦")
    func resetOnOtherTool() async throws {
        let executor = makeExecutor()
        #expect(try await executor.execute(call("look")).ok)
        #expect(try await executor.execute(call("click")).ok)
        #expect(try await executor.execute(call("look")).ok)
        #expect(try await executor.execute(call("look")).ok)
        let blocked = try await executor.execute(call("look"))
        #expect(!blocked.ok)
    }

    @Test("未配置的工具不限次")
    func unbudgetedUnlimited() async throws {
        let executor = makeExecutor()
        for _ in 0..<5 { #expect(try await executor.execute(call("click")).ok) }
    }
}
