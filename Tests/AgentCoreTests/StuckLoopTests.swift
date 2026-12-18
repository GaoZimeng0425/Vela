import Foundation
import Testing
@testable import AgentCore

/// 原地打转(2026-12-16):执行前被拦的调用记 refused;连着 3 步都没有执行就提前收口,结局 stuck。
@Suite("原地打转提前收口", .timeLimit(.minutes(1)))
struct StuckLoopTests {
    /// 按工具名剧本逐步回复的假模型(剧本耗尽后一直收口)
    final class Script: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String]
        private var n = 0
        init(_ names: [String]) { self.names = names }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let reply: AssistantMessage = lock.withLock {
                n += 1
                guard !names.isEmpty else { return AssistantMessage(text: "收口") }
                let name = names.removeFirst()
                return AssistantMessage(text: "", calls: [ToolCall(id: "c\(n)", name: name, args: ["question": "第 \(n) 次"])])
            }
            return AsyncThrowingStream { $0.yield(.done(reply)); $0.finish() }
        }
        var steps: Int { lock.withLock { n } }
    }

    /// 恒成功的工具;refusing 里的工具名执行前拦下(效果 refused)
    struct Tools: ToolExecuting {
        var refusing: Set<String> = []
        let specs = ["look", "run_script", "click"].map { ToolSpec(name: $0, description: $0, parameters: []) }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            refusing.contains(call.name) ? ToolResult(effect: .refused, detail: "未执行:前台守卫拦下") : .success("\(call.name) 完成")
        }
    }

    private func run(_ names: [String], tools: any ToolExecuting, maxSteps: Int = 30) async throws -> (LoopOutcome, Int) {
        let model = Script(names)
        let loop = AgentLoop(model: model, tools: tools, sensors: nil, system: "sys", maxSteps: maxSteps)
        let outcome = try await loop.run(Conversation(items: [.user("任务")]))
        return (outcome, model.steps)
    }

    /// 账已配对:每个调用都有结果
    private func paired(_ log: Conversation) -> Bool {
        let calls = log.items.flatMap { item -> [String] in if case .assistant(let m) = item { m.calls.map(\.id) } else { [] } }
        let results = log.items.compactMap { item -> String? in if case .toolResult(let id, _, _) = item { id } else { nil } }
        return calls == results
    }

    @Test("refused 的回喂标签与 ok:失败、标签说明这个调用没有被执行")
    func refusedTag() {
        #expect(ActionEffect.refused.modelTag == "[未执行:这个调用没有被执行]")
        #expect(!ToolResult(effect: .refused, detail: "x").ok)
    }

    @Test("连着 3 步被拦:第 3 步之后提前收口,结局 stuck、不算到步数上限,账已配对")
    func threeRefusedStepsStop() async throws {
        let (outcome, steps) = try await run(Array(repeating: "click", count: 10), tools: Tools(refusing: ["click"]))
        #expect(outcome.stuck)
        #expect(!outcome.hitStepLimit)
        #expect(steps == 3)
        #expect(paired(outcome.conversation))
    }

    @Test("中间有一步真的执行了:被拦的步数从零重数")
    func executedStepResets() async throws {
        let names = ["click", "click", "look", "click", "click", "look"]
        let (outcome, steps) = try await run(names, tools: Tools(refusing: ["click"]))
        #expect(!outcome.stuck)
        #expect(steps == 7)  // 六步调用 + 收口
    }

    @Test("第 30 步恰好凑满 3 步被拦:报原地打转,不报到步数上限")
    func stuckAtLastStep() async throws {
        let names = Array(repeating: "look", count: 27) + Array(repeating: "click", count: 3)
        let (outcome, steps) = try await run(names, tools: Tools(refusing: ["click"]), maxSteps: 30)
        #expect(steps == 30)
        #expect(outcome.stuck && !outcome.hitStepLimit)
    }

    @Test("读进用户插话:被拦的步数从零重数")
    func steerResets() async throws {
        let inbox = AgentInbox()
        final class SteerAfterTwo: LanguageModel, @unchecked Sendable {
            let inbox: AgentInbox
            private let lock = NSLock()
            private var n = 0
            init(_ inbox: AgentInbox) { self.inbox = inbox }
            func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
                let k = lock.withLock { n += 1; return n }
                if k == 2 { inbox.steer(InboxMessage(id: "s", text: "换个做法")) }
                let reply = k > 5 ? AssistantMessage(text: "好") : AssistantMessage(text: "", calls: [ToolCall(id: "c\(k)", name: "click", args: [:])])
                return AsyncThrowingStream { $0.yield(.done(reply)); $0.finish() }
            }
            var steps: Int { lock.withLock { n } }
        }
        let model = SteerAfterTwo(inbox)
        let loop = AgentLoop(model: model, tools: Tools(refusing: ["click"]), sensors: nil, system: "sys", inbox: inbox)
        let outcome = try await loop.run(Conversation(items: [.user("任务")]))
        // 第 1、2 步被拦 → 第 3 步前读到插话重数 → 第 3、4、5 步被拦,第 5 步收口
        #expect(outcome.stuck)
        #expect(model.steps == 5)
    }

    @Test("跑了但失败的不算「连着被拦」;但同一个工具连着失败 3 次、中间没执行别的工具,按原地打转收口,原因是连续失败")
    func failureIsNotRefusal() async throws {
        struct Failing: ToolExecuting {
            let specs: [ToolSpec] = []
            func execute(_ call: ToolCall) async throws -> ToolResult { ToolResult(effect: .rejected, detail: "没投递") }
        }
        let (outcome, steps) = try await run(Array(repeating: "click", count: 5), tools: Failing())
        #expect(outcome.stuck && !outcome.hitStepLimit)
        #expect(outcome.stuckReason == .repeatedFailure)
        #expect(steps == 3)  // 第 3 次失败后的步边界上收口
        #expect(paired(outcome.conversation))
    }

    @Test("一次只执行一个动作:同批多出来的调用记 refused,但这一步第一个执行了,不算被拦的一步")
    func extraCallsInBatch() async throws {
        final class Batch: LanguageModel, @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
                let reply: AssistantMessage = lock.withLock {
                    n += 1
                    return n > 4 ? AssistantMessage(text: "好")
                        : AssistantMessage(text: "", calls: [ToolCall(id: "a\(n)", name: "click", args: [:]),
                                                             ToolCall(id: "b\(n)", name: "click", args: [:])])
                }
                return AsyncThrowingStream { $0.yield(.done(reply)); $0.finish() }
            }
        }
        let loop = AgentLoop(model: Batch(), tools: Tools(), sensors: nil, system: "sys")
        let outcome = try await loop.run(Conversation(items: [.user("任务")]))
        #expect(!outcome.stuck)
        let extra = outcome.conversation.items.compactMap { item -> ToolResult? in
            if case .toolResult(let id, _, let result) = item, id.hasPrefix("b") { result } else { nil }
        }
        #expect(extra.count == 4 && extra.allSatisfy { $0.effect == .refused })
    }

    // MARK: - 复放 2026-12-16 撞墙的两场(调用序列取自会话记录,真预算层 look: 2)

    @Test("复放第 3 场(20261216-032935):第 13 步收口")
    func replaySession3() async throws {
        let names = ["run_script", "run_script", "look", "run_script", "look", "run_script", "look", "run_script"]
            + Array(repeating: "look", count: 22)
        let tools = StreakBudgetExecutor(inner: Tools(), budgets: ["look": 2])
        let (outcome, steps) = try await run(names, tools: tools)
        #expect(outcome.stuck)
        #expect(steps == 13)
    }

    @Test("复放第 4 场(20261216-033225):第 5 步收口")
    func replaySession4() async throws {
        let names = Array(repeating: "look", count: 24) + ["run_script", "look", "look", "look", "look", "look"]
        let tools = StreakBudgetExecutor(inner: Tools(), budgets: ["look": 2])
        let (outcome, steps) = try await run(names, tools: tools)
        #expect(outcome.stuck)
        #expect(steps == 5)
    }
}
