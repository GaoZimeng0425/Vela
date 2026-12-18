import Foundation
import Testing
import TestWaits
@testable import AgentCore

/// AgentLoop:全仓唯一的「观察 → 决策 → 执行 → 回喂」循环(假模型/假工具/假传感器)。
@Suite("AgentLoop", .timeLimit(.minutes(1)))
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

    private static func call(_ id: String, _ name: String) -> ToolCall {
        ToolCall(id: id, name: name, args: ["name": "备忘录"])
    }

    private func loop(_ model: any LanguageModel, _ tools: RecordingTools, _ sensor: CountingSensor, maxSteps: Int = 5,
                      events: LoopEvents = LoopEvents()) -> AgentLoop {
        AgentLoop(model: model, tools: tools, sensors: sensor, system: "sys", maxSteps: maxSteps, events: events)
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

    @Test("一轮多个调用:只执行第一个(每个动作都要先看最新屏幕,也堵住「切前台后门控读到旧 app」的窗口),其余必须回一条未执行结果")
    func onlyFirstCallPerTurn() async throws {
        let model = ScriptedModel([
            AssistantMessage(text: "", calls: [Self.call("a", "open_app"), Self.call("b", "type_text")]),
            AssistantMessage(text: "好了"),
        ])
        let tools = RecordingTools()
        // 循环自己建事件实例时挂着内置挂钩(一步多调用的规则),与生产里的接法一样
        let outcome = try await AgentLoop(model: model, tools: tools, sensors: CountingSensor(), system: "sys", maxSteps: 5).run(start)
        #expect(tools.executed == ["open_app"])
        let results = outcome.conversation.items.compactMap { item -> String? in
            if case .toolResult(let id, _, let r) = item { return "\(id):\(r.ok)" }
            return nil
        }
        #expect(results == ["a:true", "b:false"])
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
        let events = LoopEvents()
        let log = Broadcast.recording(on: events)
        _ = try await loop(model, RecordingTools(), CountingSensor(), events: events).run(start)
        let call = Self.call("c1", "open_app")
        let progress = log.all.filter {
            switch $0 {
            case .appended, .requestAppended: return false
            default: return true
            }
        }
        let expected: [Broadcast] = [
            .thinking(step: 1), .textDelta("开"),
            .executing(step: 1, call: call), .toolFinished(call: call, result: .success("open_app 完成")),
            .thinking(step: 2), .textDelta("开"),
        ]
        #expect(progress == expected)
    }

    @Test("模型抛错:包成 LoopAborted(reason「出错」)带回已入账的部分,原错误在 underlying")
    func modelErrorPropagates() async throws {
        do {
            _ = try await loop(FailingModel(), RecordingTools(), CountingSensor()).run(start)
            Issue.record("应当抛错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == LoopAborted.modelErrorReason)
            #expect(aborted.underlying is FailingModel.Boom)
            #expect(aborted.conversation.items.first == .user("用户说:记一条"))
            #expect(aborted.conversation.items.count == 2)  // user + 这一步的观察
        }
    }

    @Test("工具抛出其他错误:这个调用与同批余下都配对,包成 LoopAborted「出错」")
    func toolErrorIsPaired() async throws {
        struct Broken: Error {}
        // 两个调用都声明「不用先看最新屏幕」:排在同一步、挨个执行,前一个出错后一个要配对
        final class ThrowingTools: ToolExecuting, @unchecked Sendable {
            let specs: [ToolSpec] = [ToolSpec(name: "open_app", description: "open_app", parameters: [], needsFreshObservation: false)]
            func execute(_ call: ToolCall) async throws -> ToolResult { throw Broken() }
        }
        let model = ScriptedModel([AssistantMessage(text: "", calls: [Self.call("a", "open_app"), Self.call("b", "open_app")])])
        let loop = AgentLoop(model: model, tools: ThrowingTools(), sensors: CountingSensor(), system: "sys")
        do {
            _ = try await loop.run(start)
            Issue.record("应当抛错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == LoopAborted.toolErrorReason)
            let results = aborted.conversation.items.compactMap { item -> String? in
                if case .toolResult(let id, _, let result) = item { return "\(id):\(result.detail)" } else { return nil }
            }
            #expect(results.count == 2)
            #expect(results.first?.hasPrefix("a:出错") == true)
            #expect(results.last == "b:未执行:前一个动作出错")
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
        // 工单 13:取消现以 LoopAborted 交付(日志完整),underlying 保留取消语义
        do {
            _ = try await TestWaits.result(task)
            Issue.record("expected LoopAborted")
        } catch let aborted as LoopAborted {
            #expect(aborted.underlying is CancellationError)
        } catch {
            Issue.record("unexpected: \(error)")
        }
        #expect(model.requests.isEmpty)
        #expect(tools.executed.isEmpty)
    }

    /// 可打断的工具(run_script 等)被取消时以失败结果返回而不是抛错;循环要在工具返回后就认取消,
    /// 否则最后一步被打断时会照常收口(放提示音、播报「已执行 N 步」)。
    @Test("取消:最后一步执行中被打断 → 抛取消,不正常收口")
    func cancelledDuringLastStep() async {
        final class CancellingTools: ToolExecuting, @unchecked Sendable {
            let specs = [ToolSpec(name: "run_script", description: "跑命令", parameters: [])]
            func execute(_ call: ToolCall) async throws -> ToolResult {
                withUnsafeCurrentTask { $0?.cancel() }  // 执行中用户打断
                return .failure("已被打断,命令已终止")
            }
        }
        let model = ScriptedModel([AssistantMessage(text: "", calls: [Self.call("c", "run_script")])])
        let agent = AgentLoop(model: model, tools: CancellingTools(), sensors: CountingSensor(), system: "sys", maxSteps: 1)
        let start = self.start
        // 工单 13:打断以 LoopAborted 交付,工具结果已入账(真实结果保留),运行器拿得到完整日志
        do {
            _ = try await agent.run(start)
            Issue.record("expected LoopAborted")
        } catch let aborted as LoopAborted {
            #expect(aborted.underlying is CancellationError)
            let results = aborted.conversation.items.compactMap { item -> String? in
                if case .toolResult(let id, _, let result) = item, !result.ok { return "\(id)|\(result.detail)" } else { return nil }
            }
            #expect(results == ["c|已被打断,命令已终止"])  // 真实结果配对,不重复、不缺
        } catch {
            Issue.record("unexpected: \(error)")
        }
    }

    // 工单 13:拒绝放行 → 被拒调用与同批余下调用都有配对结果,日志随 LoopAborted 交付
    @Test func gateDeniedPairsAllCallsAndDeliversLog() async throws {
        final class DenyingTools: ToolExecuting, @unchecked Sendable {
            let specs = [ToolSpec(name: "press_key", description: "按键", parameters: [])]
            func execute(_ call: ToolCall) async throws -> ToolResult {
                throw GateDenied(reason: "终端里的回车需要放行")
            }
        }
        let model = ScriptedModel([AssistantMessage(text: "", calls: [
            Self.call("c1", "press_key"), Self.call("c2", "press_key"),
        ])])
        let agent = AgentLoop(model: model, tools: DenyingTools(), sensors: CountingSensor(), system: "sys", maxSteps: 1)
        do {
            _ = try await agent.run(start)
            Issue.record("expected LoopAborted")
        } catch let aborted as LoopAborted {
            #expect(aborted.underlying is GateDenied)
            let texts = aborted.conversation.items.compactMap { item -> String? in
                if case .toolResult(let id, _, let result) = item, !result.ok { return "\(id)|\(result.detail)" } else { return nil }
            }
            #expect(texts == ["c1|已取消:放行被拒——终端里的回车需要放行", "c2|已取消:会话被打断"])
        } catch {
            Issue.record("unexpected: \(error)")
        }
    }

    // MARK: - appended(ADR-0020:会话记录逐条落盘的来源)

    private static func appended(_ events: [Broadcast]) -> [ConversationItem] {
        events.compactMap { if case .appended(let entry) = $0 { return entry.item } else { return nil } }
    }

    @Test("appended:每次追加日志都上报,起始条目 + 上报条目 = 最终日志")
    func appendedMirrorsLog() async throws {
        let model = ScriptedModel([
            AssistantMessage(text: "先打开", calls: [Self.call("c1", "open_app"), Self.call("c2", "open_app")]),
            AssistantMessage(text: "都办好了"),
        ])
        let events = LoopEvents()
        let log = Broadcast.recording(on: events)
        let outcome = try await loop(model, RecordingTools(), CountingSensor(), events: events).run(start)
        #expect(start.items + Self.appended(log.all) == outcome.conversation.items)
    }

    @Test("appended:中止路径(拒绝放行)补配对的条目也上报,与交付的日志一致")
    func appendedMirrorsAbortedLog() async throws {
        final class DenyingTools: ToolExecuting, @unchecked Sendable {
            let specs = [ToolSpec(name: "press_key", description: "按键", parameters: [])]
            func execute(_ call: ToolCall) async throws -> ToolResult { throw GateDenied(reason: "不放行") }
        }
        let model = ScriptedModel([AssistantMessage(text: "", calls: [
            Self.call("c1", "press_key"), Self.call("c2", "press_key"),
        ])])
        let events = LoopEvents()
        let log = Broadcast.recording(on: events)
        let agent = AgentLoop(model: model, tools: DenyingTools(), sensors: CountingSensor(), system: "sys", maxSteps: 1,
                              events: events)
        do {
            _ = try await agent.run(start)
            Issue.record("expected LoopAborted")
        } catch let aborted as LoopAborted {
            #expect(start.items + Self.appended(log.all) == aborted.conversation.items)
        }
    }

    @Test("同次运行里调用 id 重复(账上已有、或同一步里两个):改写成「原 id_序号」,各不相同")
    func duplicateCallIDsRewritten() {
        var used: Set<String> = ["call_click"]
        let reply = AssistantMessage(text: "", calls: [ToolCall(id: "call_click", name: "click", args: [:]),
                                                      ToolCall(id: "call_click", name: "click", args: [:]),
                                                      ToolCall(id: "fresh", name: "press_key", args: [:])])
        let unique = AgentLoop.uniquingCallIDs(reply, used: &used)
        #expect(unique.calls.map(\.id) == ["call_click_2", "call_click_3", "fresh"])
        #expect(unique.calls.map(\.name) == ["click", "click", "press_key"])
        let untouched = AssistantMessage(text: "x", calls: [ToolCall(id: "other", name: "click", args: [:])])
        #expect(AgentLoop.uniquingCallIDs(untouched, used: &used) == untouched)
    }
}
