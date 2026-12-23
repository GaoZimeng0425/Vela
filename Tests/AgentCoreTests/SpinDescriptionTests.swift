import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 空转识别不看模型写的描述:同一条命令换个说法再发,还是同一个调用
@Suite("空转识别与命令描述", .timeLimit(.minutes(1)))
struct SpinDescriptionTests {
    private func blocked(_ calls: [ToolCall]) async throws -> [Int] {
        let events = LoopEvents()
        SpinDetection(events)
        let plan = try await events.emit(PlanCalls(step: 1, calls: calls))
        return plan.verdicts.keys.sorted()
    }

    @Test("run_script 只换描述:第 4 次起拦下;命令真变了不拦")
    func rewordingDoesNotReset() async throws {
        let reworded = (1...4).map { ToolCall(id: "c\($0)", name: "run_script", args: ["command": "ls", "description": "第 \($0) 种说法"]) }
        #expect(try await blocked(reworded) == [3])
        let different = (1...4).map { ToolCall(id: "c\($0)", name: "run_script", args: ["command": "ls \($0)", "description": "列文件"]) }
        #expect(try await blocked(different).isEmpty)
    }

    @Test("别的工具的 description 是正经参数,照旧算不同的调用")
    func otherToolsKeepDescription() async throws {
        let calls = (1...4).map { ToolCall(id: "c\($0)", name: "mcp__pulse__create_note", args: ["description": "第 \($0) 条"]) }
        #expect(try await blocked(calls).isEmpty)
    }
}
