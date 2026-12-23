import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 后台命令在循环这一层的几处(2026-12-21):布尔参数取值、放行卡写明放后台、wait_script 不算同参数重复。
@Suite(.timeLimit(.minutes(1)))
struct BackgroundScriptsTests {
    typealias AssistantMessage = AgentCore.AssistantMessage

    @Test("ToolCall 取布尔:JSON 的 true / false,字符串写的也认,别的 nil")
    func boolAccessor() {
        let call = ToolCall(id: "c", name: "run_script", arguments: .object([
            "a": .bool(true), "b": .string("FALSE"), "c": .string("yes"), "d": .number(1),
        ]))
        #expect(call.bool("a") == true)
        #expect(call.bool("b") == false)
        #expect(call.bool("c") == nil && call.bool("d") == nil && call.bool("missing") == nil)
    }

    @Test("run_script 放后台:照旧按命令原文 confirm(放行记忆不变),卡上写明放后台;不放后台的话不变")
    func backgroundOnApprovalCard() {
        let keeper = RuleTableGateKeeper()
        let call = ToolCall(id: "c", name: "run_script", arguments: .object(["command": .string("du -sh ~"), "background": .bool(true)]))
        guard case .confirm(let ruleID, let reason) = keeper.verdict(for: call, frontmostBundleID: nil) else {
            Issue.record("放后台的命令也要 confirm")
            return
        }
        #expect(ruleID == "run-script:du -sh ~")
        #expect(reason.contains("放后台") && reason.contains("du -sh ~"))
        let plain = keeper.verdict(for: ToolCall(name: "run_script", args: ["command": "du -sh ~"]), frontmostBundleID: nil)
        #expect(plain == .confirm(ruleID: "run-script:du -sh ~", reason: "执行命令?\ndu -sh ~"))
    }

    @Test("stop_script 不出放行卡:停的是自己这次运行起的命令;起命令的那一下照旧要放行")
    func stopNeedsNoApproval() {
        let keeper = RuleTableGateKeeper()
        for app in [nil, "com.apple.Terminal"] {
            #expect(keeper.verdict(for: ToolCall(name: "stop_script", args: ["job": "job-1"]), frontmostBundleID: app) == .pass)
        }
        #expect(keeper.verdict(for: ToolCall(name: "run_script", args: ["command": "kill 1"]), frontmostBundleID: nil) != .pass)
    }

    // MARK: - 空转识别

    /// 每次都发同一条调用的假模型(发满 `times` 次后收口)
    final class SameCall: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private let tool: String
        private let times: Int
        private var n = 0

        init(tool: String, times: Int) {
            self.tool = tool
            self.times = times
        }

        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let reply: AssistantMessage = lock.withLock {
                n += 1
                return n <= times ? AssistantMessage(text: "", calls: [ToolCall(id: "c\(n)", name: tool, args: ["job": "job-1"])])
                    : AssistantMessage(text: "收口")
            }
            return AsyncThrowingStream { $0.yield(.done(reply)); $0.finish() }
        }
    }

    /// `failing` 里的工具一律失败,其余成功
    struct Tools: ToolExecuting {
        var failing: Set<String> = []
        var specs: [ToolSpec] { ["wait_script", "look"].map { ToolSpec(name: $0, description: $0, parameters: []) } }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            failing.contains(call.name) ? .failure("\(call.name) 没等到") : .success("\(call.name) 好了")
        }
    }

    private func run(_ tool: String, times: Int, failing: Set<String> = []) async throws -> (LoopOutcome, Int) {
        let model = SameCall(tool: tool, times: times)
        let loop = AgentLoop(model: model, tools: Tools(failing: failing), sensors: nil, system: "sys", maxSteps: 30)
        let session = try makeSession()
        let outcome = try await loop.run(session, opening: [OpeningInput(id: nil, text: "任务")])
        return (outcome, session.toolResults.count)
    }

    @Test("wait_script 同一个任务号连着等 8 次:都执行,不算原地打转")
    func pollingIsNotSpinning() async throws {
        let (outcome, results) = try await run("wait_script", times: 8)
        #expect(!outcome.stuck && !outcome.hitStepLimit)
        #expect(results == 8)
    }

    @Test("对照:别的工具同参数执行 3 次后被拦,连着 3 步被拦就收口(行为不变)")
    func otherToolsStillBlocked() async throws {
        let (outcome, results) = try await run("look", times: 8)
        #expect(outcome.stuck && outcome.stuckReason == .repeatedCall)
        #expect(results == 6) // 3 次执行 + 3 次被拦(被拦的也回喂)
    }

    @Test("wait_script 连着失败 3 次:照样按原地打转收口(豁免的只有同参数重复那一路)")
    func pollingFailuresStillStop() async throws {
        let (outcome, results) = try await run("wait_script", times: 8, failing: ["wait_script"])
        #expect(outcome.stuck && outcome.stuckReason == .repeatedFailure)
        #expect(results == 3)
    }
}
