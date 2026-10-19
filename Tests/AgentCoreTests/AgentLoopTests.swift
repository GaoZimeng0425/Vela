import Foundation
import Testing
@testable import AgentCore

/// AgentLoop:全仓唯一的「观察 → 决策 → 执行 → 回喂」循环(假模型/假工具/假传感器)。
@Suite("AgentLoop")
struct AgentLoopTests {
    // MARK: - 替身

    /// 按剧本逐轮回复的假模型(剧本耗尽后一直重复最后一条);记录每轮看到的条目。
    final class ScriptedModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [AssistantMessage]
        private var seen: [[ConversationItem]] = []
        private let deltas: [String]
        init(_ replies: [AssistantMessage], deltas: [String] = []) {
            self.replies = replies
            self.deltas = deltas
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let reply: AssistantMessage = lock.withLock {
                seen.append(request.items)
                return replies.count > 1 ? replies.removeFirst() : replies[0]
            }
            let deltas = self.deltas
            return AsyncThrowingStream { continuation in
                for d in deltas { continuation.yield(.textDelta(d)) }
                continuation.yield(.done(reply))
                continuation.finish()
            }
        }
        var requests: [[ConversationItem]] { lock.withLock { seen } }
    }

    struct FailingModel: LanguageModel {
        struct Boom: Error {}
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            AsyncThrowingStream { $0.finish(throwing: Boom()) }
        }
    }

    final class RecordingTools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [ToolCall] = []
        let failing: Set<String>
        init(failing: Set<String> = []) { self.failing = failing }
        let specs = [ToolSpec(name: "open_app", description: "打开应用", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { calls.append(call) }
            return failing.contains(call.name) ? .failure("没干成") : .success("\(call.name) 完成")
        }
        var executed: [String] { lock.withLock { calls.map(\.name) } }
    }

    final class CountingSensor: Sensing, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func observe() async -> Observation {
            let i = lock.withLock { n += 1; return n }
            return Observation(text: "屏幕#\(i)")
        }
        var count: Int { lock.withLock { n } }
    }

    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [LoopEvent] = []
        func add(_ e: LoopEvent) { lock.withLock { items.append(e) } }
        var all: [LoopEvent] { lock.withLock { items } }
    }

    private static func call(_ id: String, _ name: String) -> ToolCall {
        ToolCall(id: id, name: name, args: ["name": "备忘录"])
    }

    private func loop(_ model: any LanguageModel, _ tools: RecordingTools, _ sensor: CountingSensor, maxSteps: Int = 5) -> AgentLoop {
        AgentLoop(model: model, tools: tools, sensors: sensor, system: "sys", maxSteps: maxSteps)
    }

    private let start = Conversation(items: [.user("用户说:记一条")])

    // MARK: - 用例

    @Test("纯对话:一轮收口,不执行工具")
    func talkOnly() async throws {
        let tools = RecordingTools()
        let sensor = CountingSensor()
        let outcome = try await loop(ScriptedModel([AssistantMessage(text: "十月十九")]), tools, sensor).run(start)
        #expect(outcome.finalText == "十月十九")
        #expect(!outcome.hitStepLimit)
        #expect(tools.executed.isEmpty)
        #expect(sensor.count == 1)
    }

    @Test("多步:每轮重采观察,工具结果按 callID 回喂,最后收口")
    func multiStep() async throws {
        let model = ScriptedModel([
            AssistantMessage(text: "先打开", calls: [Self.call("c1", "open_app")]),
            AssistantMessage(text: "", calls: [Self.call("c2", "type_text")]),
            AssistantMessage(text: "都办好了"),
        ])
        let tools = RecordingTools()
        let sensor = CountingSensor()
        let outcome = try await loop(model, tools, sensor).run(start)

        #expect(tools.executed == ["open_app", "type_text"])
        #expect(sensor.count == 3)
        #expect(outcome.finalText == "都办好了")
        #expect(outcome.lastToolOK)
        // 每轮只带最新观察;第三轮看到:user + assistant/result×2 + 最新观察
        let third = model.requests[2]
        #expect(third.first == .user("用户说:记一条"))
        #expect(third.last == .observation(Observation(text: "屏幕#3")))
        let observationCount = third.filter { item in
            if case .observation = item { return true }
            return false
        }.count
        #expect(observationCount == 1)
        #expect(third.contains(.toolResult(callID: "c2", name: "type_text", result: .success("type_text 完成"))))
        // 日志完整保留全部观察(压缩只发生在发给模型时):user + 3 观察 + 3 回复 + 2 结果
        let expectedCount = 9
        #expect(outcome.conversation.items.count == expectedCount)
    }

    @Test("一轮多个调用:顺序执行;前一个失败则后续不执行但必须回一条结果(协议要求每个 call 都有 tool 消息)")
    func parallelCallsStopAfterFailure() async throws {
        let model = ScriptedModel([
            AssistantMessage(text: "", calls: [Self.call("a", "bad"), Self.call("b", "open_app")]),
            AssistantMessage(text: "失败了"),
        ])
        let tools = RecordingTools(failing: ["bad"])
        let outcome = try await loop(model, tools, CountingSensor()).run(start)
        #expect(tools.executed == ["bad"])
        let results = outcome.conversation.items.compactMap { item -> String? in
            if case .toolResult(let id, _, let r) = item { return "\(id):\(r.ok)" }
            return nil
        }
        #expect(results == ["a:false", "b:false"])
        #expect(!outcome.lastToolOK)
    }

    @Test("步数上限:执行 maxSteps 步后强制收口,标记 hitStepLimit")
    func stepLimit() async throws {
        let model = ScriptedModel([AssistantMessage(text: "再来", calls: [Self.call("c", "open_app")])])
        let tools = RecordingTools()
        let sensor = CountingSensor()
        let outcome = try await loop(model, tools, sensor, maxSteps: 3).run(start)
        #expect(tools.executed.count == 3)
        #expect(sensor.count == 3)
        #expect(outcome.hitStepLimit)
        #expect(outcome.finalText == "再来")
    }

    @Test("事件:thinking / textDelta / executing / toolFinished 按序上报")
    func events() async throws {
        let model = ScriptedModel(
            [AssistantMessage(text: "开", calls: [Self.call("c1", "open_app")]), AssistantMessage(text: "好")],
            deltas: ["开"])
        let log = EventLog()
        _ = try await loop(model, RecordingTools(), CountingSensor()).run(start) { log.add($0) }
        let call = Self.call("c1", "open_app")
        let expected: [LoopEvent] = [
            .thinking(step: 1), .textDelta("开"),
            .executing(step: 1, call: call), .toolFinished(call: call, result: .success("open_app 完成")),
            .thinking(step: 2), .textDelta("开"),
        ]
        #expect(log.all == expected)
    }

    @Test("模型抛错:原样冒泡")
    func modelErrorPropagates() async {
        await #expect(throws: FailingModel.Boom.self) {
            _ = try await loop(FailingModel(), RecordingTools(), CountingSensor()).run(start)
        }
    }

    @Test("取消:已取消的任务不再问模型、不执行工具")
    func cancellation() async {
        let model = ScriptedModel([AssistantMessage(text: "", calls: [Self.call("c", "open_app")])])
        let tools = RecordingTools()
        let agent = loop(model, tools, CountingSensor())
        let start = self.start
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await agent.run(start)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(model.requests.isEmpty)
        #expect(tools.executed.isEmpty)
    }
}
