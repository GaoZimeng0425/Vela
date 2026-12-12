import Foundation
import Testing
@testable import AgentCore

/// 接口报「上下文超长」(ADR-0024 4.8 第 3 条):强制压缩一次再重发一次,仍超长才按模型出错收尾。
@Suite("上下文超长强制压缩")
struct ContextOverflowLoopTests {
    /// 前 `overflows` 次请求报超长,之后按剧本回复;记下每次请求所见。
    final class OverflowingModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        private var seen: [[ConversationItem]] = []
        private let reply: AssistantMessage
        init(overflows: Int, reply: AssistantMessage = AssistantMessage(text: "好")) {
            remaining = overflows
            self.reply = reply
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let overflow = lock.withLock { () -> Bool in
                seen.append(request.items)
                defer { remaining -= 1 }
                return remaining > 0
            }
            let reply = reply
            return AsyncThrowingStream {
                if overflow { $0.finish(throwing: ContextWindowExceeded(detail: "Prompt 超长")); return }
                $0.yield(.done(reply))
                $0.finish()
            }
        }
        var requests: [[ConversationItem]] { lock.withLock { seen } }
    }

    /// 记下每次检查的触发原因;强制时追加一条短版盖住 #1。
    final class RecordingCompactor: Compacting, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [CompactionReason] = []
        let appendsOnOverflow: Bool
        init(appendsOnOverflow: Bool = true) { self.appendsOnOverflow = appendsOnOverflow }
        func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
            lock.withLock { seen.append(reason) }
            guard reason == .contextOverflow, appendsOnOverflow else { return ledger }
            return (try? ledger.appendingReplacement(.user("〔短〕"), covering: [1])) ?? ledger
        }
        var reasons: [CompactionReason] { lock.withLock { seen } }
    }

    struct NoTools: ToolExecuting {
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult { .success("") }
    }

    struct Quiet: Sensing {
        func observe() async -> Observation { Observation(text: "屏") }
    }

    private let start = Conversation(items: [.user("很长的一段")])

    @Test("超长一次:强制压缩后重发,第二次请求里是压缩后的视图,不重新采观察")
    func retriesOnceAfterForcedCompaction() async throws {
        let model = OverflowingModel(overflows: 1)
        let compactor = RecordingCompactor()
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s", compactor: compactor)
        let outcome = try await loop.run(start)
        #expect(outcome.finalText == "好")
        #expect(compactor.reasons == [.stepBoundary, .contextOverflow])
        #expect(model.requests.count == 2)
        #expect(model.requests[0].first == .user("很长的一段"))
        #expect(model.requests[1].first == .user("〔短〕"))
        #expect(outcome.conversation.items.filter { if case .observation = $0 { return true }; return false }.count == 1)
    }

    @Test("重发仍超长:按模型出错收尾,底层错误是上下文超长")
    func secondOverflowAborts() async throws {
        let model = OverflowingModel(overflows: 2)
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s", compactor: RecordingCompactor())
        do {
            _ = try await loop.run(start)
            Issue.record("应当出错")
        } catch let aborted as LoopAborted {
            #expect(aborted.reason == LoopAborted.modelErrorReason)
            #expect(aborted.underlying is ContextWindowExceeded)
            #expect(model.requests.count == 2)
        }
    }

    @Test("强制压缩压不出东西:不白发第二次,直接按模型出错收尾")
    func nothingToCompactNoRetry() async throws {
        let model = OverflowingModel(overflows: 5)
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s",
                             compactor: RecordingCompactor(appendsOnOverflow: false))
        await #expect(throws: LoopAborted.self) { _ = try await loop.run(start) }
        #expect(model.requests.count == 1)
    }

    @Test("压缩检查拿到的是这一步的状态块,与发出的请求尾部同一份")
    func envelopeCarriesRuntimeContext() async throws {
        final class EnvelopeProbe: Compacting, @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [RequestEnvelope] = []
            func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
                lock.withLock { seen.append(envelope) }
                return ledger
            }
            var envelopes: [RequestEnvelope] { lock.withLock { seen } }
        }
        let state = ContextState()
        await state.note(apps: ["备忘录"])
        let probe = EnvelopeProbe()
        let loop = AgentLoop(model: OverflowingModel(overflows: 0), tools: NoTools(), sensors: Quiet(), system: "s",
                             context: state, compactor: probe)
        _ = try await loop.run(start)
        let expected = await state.render()
        #expect(probe.envelopes.map(\.runtimeContext) == [expected])
        #expect(probe.envelopes.first?.system == "s")
    }

    // MARK: - 强制压缩期间的插话、取消,与真实瘦身端到端

    /// 按剧本逐次:nil = 报上下文超长,否则回这条;记下每次请求所见。
    final class ScriptedModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var script: [AssistantMessage?]
        private var seen: [[ConversationItem]] = []
        init(_ script: [AssistantMessage?]) { self.script = script }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let next = lock.withLock { () -> AssistantMessage? in
                seen.append(request.items)
                return script.count > 1 ? script.removeFirst() : script[0]
            }
            return AsyncThrowingStream {
                guard let reply = next else { $0.finish(throwing: ContextWindowExceeded(detail: "Prompt 超长")); return }
                $0.yield(.done(reply))
                $0.finish()
            }
        }
        var requests: [[ConversationItem]] { lock.withLock { seen } }
    }

    /// 强制压缩时跑一次钩子(插话 / 取消),再追加一条短版盖住 #1。
    final class HookedCompactor: Compacting, @unchecked Sendable {
        private let hook: @Sendable () -> Void
        init(_ hook: @escaping @Sendable () -> Void) { self.hook = hook }
        func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
            guard reason == .contextOverflow else { return ledger }
            hook()
            return (try? ledger.appendingReplacement(.user("〔短〕"), covering: [1])) ?? ledger
        }
    }

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [LoopEvent] = []
        func add(_ e: LoopEvent) { lock.withLock { items.append(e) } }
        var all: [LoopEvent] { lock.withLock { items } }
    }

    @Test("强制压缩期间到的插话:重发那次不带,下一个步边界才入账,且只入一次")
    func steerDuringForcedCompaction() async throws {
        let inbox = AgentInbox()
        let model = ScriptedModel([nil, AssistantMessage(text: "先回"), AssistantMessage(text: "再回")])
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s", inbox: inbox,
                             compactor: HookedCompactor { inbox.steer(InboxMessage(id: "e1", text: "插一句")) })
        let events = Events()
        let outcome = try await loop.run(start) { events.add($0) }
        #expect(outcome.finalText == "再回")
        #expect(model.requests.count == 3)
        #expect(!model.requests[1].contains(.user("插一句")))  // 重发不夹插话
        #expect(model.requests[2].filter { $0 == .user("插一句") }.count == 1)
        #expect(outcome.conversation.items.filter { $0 == .user("插一句") }.count == 1)
        #expect(events.all.filter { if case .inputRead = $0 { return true }; return false }.count == 1)
    }

    @Test("强制压缩期间被取消:走打断收尾,不重发")
    func cancelledDuringForcedCompaction() async throws {
        let model = ScriptedModel([nil, AssistantMessage(text: "不该到这")])
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s",
                             compactor: HookedCompactor { withUnsafeCurrentTask { $0?.cancel() } })
        do {
            _ = try await loop.run(start)
            Issue.record("应当被打断")
        } catch let aborted as LoopAborted {
            #expect(aborted.underlying is CancellationError)
            #expect(aborted.reason == "打断")
            #expect(model.requests.count == 1)
        }
    }

    struct BigTools: ToolExecuting {
        let specs = [ToolSpec(name: "shell", description: "跑命令", parameters: [])]
        let output: String
        func execute(_ call: ToolCall) async throws -> ToolResult { .success(output) }
    }

    @Test("端到端:真实瘦身器 + 报超长的模型——触发线远未到,接口一拒就把超长结果瘦掉重发")
    func realSlimmingOnOverflow() async throws {
        let big = String(repeating: "长", count: 20_000)
        let model = ScriptedModel([
            AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
            nil,
            AssistantMessage(text: "完成"),
        ])
        let slimmer = ToolResultSlimming(budget: ContextBudget(windowTokens: 10_000_000))
        let loop = AgentLoop(model: model, tools: BigTools(output: big), sensors: Quiet(), system: "s", compactor: slimmer)
        let events = Events()
        let outcome = try await loop.run(start) { events.add($0) }
        #expect(outcome.finalText == "完成")
        #expect(model.requests.count == 3)
        func results(_ items: [ConversationItem]) -> [String] {
            items.compactMap { if case .toolResult(_, _, let r) = $0 { return r.detail } else { return nil } }
        }
        #expect(results(model.requests[1]) == [big])  // 被拒的那次带的是原文
        let resent = try #require(results(model.requests[2]).first)
        #expect(resent.contains("完整内容见 #5"))  // #1 用户 #2 观察 #3 请求配置 #4 回复 #5 结果
        #expect(resent.unicodeScalars.count < 6_000)
        #expect(events.all.filter { if case .compactionAppended = $0 { return true }; return false }.count == 1)
        #expect(outcome.conversation.items.contains(.toolResult(callID: "c1", name: "shell", result: .success(big))))
    }
}
