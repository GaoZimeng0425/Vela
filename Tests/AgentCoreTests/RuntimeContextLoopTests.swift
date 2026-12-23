import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 第 6 步给主 Agent 留的两个口:不观察屏幕的循环、可注入的请求尾部状态(RuntimeContextProviding)。
@Suite("循环:不观察屏幕 / 注入请求尾部状态", .timeLimit(.minutes(1)))
struct RuntimeContextLoopTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    /// 每步记下请求的条目与尾部状态;第一步调一次工具,之后收口
    final class CapturingModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ModelRequest] = []
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let step = lock.withLock { () -> Int in
                seen.append(request)
                return seen.count
            }
            let reply = step == 1
                ? AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "dispatch_task", args: [:])])
                : AssistantMessage(text: "好了", calls: [])
            return AsyncThrowingStream { continuation in
                continuation.yield(.done(reply))
                continuation.finish()
            }
        }

        var requests: [ModelRequest] { lock.withLock { seen } }
    }

    struct OkTools: ToolExecuting {
        let specs = [ToolSpec(name: "dispatch_task", description: "派活", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult { .success("已派发") }
    }

    /// 每次现画都不同的尾部状态(模拟看板在两步之间变了)
    final class CountingContext: RuntimeContextProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func render() async -> String {
            let i = lock.withLock { () -> Int in
                n += 1
                return n
            }
            return "在途任务表 #\(i)"
        }
    }

    struct EmptyContext: RuntimeContextProviding {
        func render() async -> String { "" }
    }

    /// 记下每次压缩检查拿到的请求外壳,什么都不动
    final class EnvelopeSpy: Compacting, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [RequestEnvelope] = []
        func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
            lock.withLock { seen.append(envelope) }
            return false
        }

        var envelopes: [RequestEnvelope] { lock.withLock { seen } }
    }

    @Test("不给传感器:每步不追加观察条目,请求里也没有观察")
    func noSensors() async throws {
        let model = CapturingModel()
        let session = try makeSession()
        let outcome = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s")
            .run(session, opening: [OpeningInput(id: nil, text: "用户说:「扫一下下载」")])
        #expect(session.events(of: "vela/observation").isEmpty)
        #expect(model.requests.count == 2)
        for request in model.requests {
            #expect(!request.items.contains { if case .observation = $0 { true } else { false } })
        }
        #expect(outcome.finalText == "好了")
    }

    @Test("不给传感器:压缩检查拿到的外壳标明不观察(记账不为截图留余量)")
    func noSensorsEnvelopeNotObserving() async throws {
        let spy = EnvelopeSpy()
        _ = try await AgentLoop(model: CapturingModel(), tools: OkTools(), sensors: nil, system: "s", compactor: spy)
            .run(try makeSession(), opening: [OpeningInput(id: nil, text: "用户说:「扫一下下载」")])
        #expect(!spy.envelopes.isEmpty)
        #expect(spy.envelopes.allSatisfy { !$0.observes })
    }

    @Test("注入的尾部状态每步现画一份,经 runtimeContext 出请求,不进账")
    func injectedContext() async throws {
        let model = CapturingModel()
        let session = try makeSession()
        _ = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                events: LoopEvents().tail(CountingContext()))
            .run(session, opening: [OpeningInput(id: nil, text: "用户说:「扫一下下载」")])
        #expect(model.requests.map(\.runtimeContext) == ["在途任务表 #1", "在途任务表 #2"])
        #expect(model.requests.allSatisfy { $0.system == "s" })
        // 每条请求记下当时现画的原文(按日志复原历史请求用);不进给模型的历史
        #expect(requestTails(session).map(\.perStep) == ["在途任务表 #1", "在途任务表 #2"])
        #expect(!session.modelItems.contains { item in
            if case .user(let text) = item { text.contains("在途任务表") } else { false }
        })
    }

    @Test("尾部状态现画为空串:这一步不带")
    func emptyContext() async throws {
        let model = CapturingModel()
        _ = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                events: LoopEvents().tail(EmptyContext()))
            .run(try makeSession(), opening: [OpeningInput(id: nil, text: "用户说:「你好」")])
        #expect(model.requests.allSatisfy { $0.runtimeContext == nil })
    }

    @Test("ContextState 照旧可作尾部状态注入")
    func contextStateConforms() async throws {
        let state = ContextState()
        await state.note(apps: ["备忘录"])
        let provider: any RuntimeContextProviding = state
        #expect(await provider.render().contains("备忘录"))
    }
}
