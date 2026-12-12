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
        private var seen: [CompactionTrigger] = []
        let appendsOnOverflow: Bool
        init(appendsOnOverflow: Bool = true) { self.appendsOnOverflow = appendsOnOverflow }
        func compact(_ ledger: Conversation, preamble: RequestPreamble, trigger: CompactionTrigger) async -> Conversation {
            lock.withLock { seen.append(trigger) }
            guard trigger == .contextOverflow, appendsOnOverflow else { return ledger }
            return (try? ledger.appendingReplacement(.user("〔短〕"), covering: [1])) ?? ledger
        }
        var triggers: [CompactionTrigger] { lock.withLock { seen } }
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
        #expect(compactor.triggers == [.stepBoundary, .contextOverflow])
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
    func preambleCarriesRuntimeContext() async throws {
        final class PreambleProbe: Compacting, @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [RequestPreamble] = []
            func compact(_ ledger: Conversation, preamble: RequestPreamble, trigger: CompactionTrigger) async -> Conversation {
                lock.withLock { seen.append(preamble) }
                return ledger
            }
            var preambles: [RequestPreamble] { lock.withLock { seen } }
        }
        let state = ContextState()
        await state.note(apps: ["备忘录"])
        let probe = PreambleProbe()
        let loop = AgentLoop(model: OverflowingModel(overflows: 0), tools: NoTools(), sensors: Quiet(), system: "s",
                             context: state, compactor: probe)
        _ = try await loop.run(start)
        let expected = await state.render()
        #expect(probe.preambles.map(\.runtimeContext) == [expected])
        #expect(probe.preambles.first?.system == "s")
    }
}
