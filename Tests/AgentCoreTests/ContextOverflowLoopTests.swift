import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 接口报「上下文超长」(ADR-0024 4.8 第 3 条):强制压缩一次再重发一次,仍超长才按模型出错收尾。
@Suite("上下文超长强制压缩", .timeLimit(.minutes(1)))
struct ContextOverflowLoopTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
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

    /// 记下每次检查的触发原因;强制时追加一条短版盖住第一句用户的话。
    final class RecordingCompactor: Compacting, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [CompactionReason] = []
        let appendsOnOverflow: Bool
        init(appendsOnOverflow: Bool = true) { self.appendsOnOverflow = appendsOnOverflow }
        func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
            lock.withLock { seen.append(reason) }
            guard reason == .contextOverflow, appendsOnOverflow else { return false }
            return (try? replaceFirstUserMessage(in: session, with: "〔短〕")) ?? false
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

    private static let opening = [OpeningInput(id: nil, text: "很长的一段")]

    @Test("超长一次:强制压缩后重发,第二次请求里是压缩后的视图,不重新采观察")
    func retriesOnceAfterForcedCompaction() async throws {
        let model = OverflowingModel(overflows: 1)
        let compactor = RecordingCompactor()
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s", compactor: compactor)
        let session = try makeSession()
        let outcome = try await loop.run(session, opening: Self.opening)
        #expect(outcome.finalText == "好")
        #expect(compactor.reasons == [.stepBoundary, .contextOverflow])
        #expect(model.requests.count == 2)
        #expect(model.requests[0].first == .user("很长的一段"))
        #expect(model.requests[1].first == .user("〔短〕"))
        #expect(session.events(of: "vela/observation").count == 1)
        // 原来那句仍在日志里,只是被盖掉了
        #expect(session.userTexts == ["很长的一段", "〔短〕"])
    }

    @Test("重发仍超长:按模型出错收尾,底层错误是上下文超长")
    func secondOverflowAborts() async throws {
        let model = OverflowingModel(overflows: 2)
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s", compactor: RecordingCompactor())
        do {
            _ = try await loop.run(try makeSession(), opening: Self.opening)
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
        await #expect(throws: LoopAborted.self) { _ = try await loop.run(try makeSession(), opening: Self.opening) }
        #expect(model.requests.count == 1)
    }

    @Test("压缩检查拿到的是这一步的状态块,与发出的请求尾部同一份")
    func envelopeCarriesRuntimeContext() async throws {
        final class EnvelopeProbe: Compacting, @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [RequestEnvelope] = []
            func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
                lock.withLock { seen.append(envelope) }
                return false
            }

            var envelopes: [RequestEnvelope] { lock.withLock { seen } }
        }
        let state = ContextState()
        await state.note(apps: ["备忘录"])
        let probe = EnvelopeProbe()
        let loop = AgentLoop(model: OverflowingModel(overflows: 0), tools: NoTools(), sensors: Quiet(), system: "s",
                             compactor: probe, events: LoopEvents().tail(state))
        _ = try await loop.run(try makeSession(), opening: Self.opening)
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

    /// 强制压缩时跑一次钩子(插话 / 取消),再把第一句用户的话换成短版。
    final class HookedCompactor: Compacting, @unchecked Sendable {
        private let hook: @Sendable () -> Void
        init(_ hook: @escaping @Sendable () -> Void) { self.hook = hook }
        func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
            guard reason == .contextOverflow else { return false }
            hook()
            return (try? replaceFirstUserMessage(in: session, with: "〔短〕")) ?? false
        }
    }

    @Test("强制压缩期间到的插话:重发那次不带,下一个步边界才入账,且只入一次")
    func steerDuringForcedCompaction() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let model = ScriptedModel([nil, AssistantMessage(text: "先回"), AssistantMessage(text: "再回")])
        let events = LoopEvents()
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s", inbox: inbox,
                             compactor: HookedCompactor { try? inbox.steer("插一句", id: "e1") }, events: events)
        let outcome = try await loop.run(world.session, opening: Self.opening)
        #expect(outcome.finalText == "再回")
        #expect(model.requests.count == 3)
        #expect(!model.requests[1].contains(.user("插一句"))) // 重发不夹插话
        #expect(model.requests[2].filter { $0 == .user("插一句") }.count == 1)
        #expect(world.session.userTexts.filter { $0 == "插一句" }.count == 1)
        #expect(try inbox.nextStep.isEmpty) // 读走的那条不留在插队格
    }

    @Test("强制压缩期间被取消:走打断收尾,不重发")
    func cancelledDuringForcedCompaction() async throws {
        let model = ScriptedModel([nil, AssistantMessage(text: "不该到这")])
        let loop = AgentLoop(model: model, tools: NoTools(), sensors: Quiet(), system: "s",
                             compactor: HookedCompactor { withUnsafeCurrentTask { $0?.cancel() } })
        do {
            _ = try await loop.run(try makeSession(), opening: Self.opening)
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
        let events = LoopEvents()
        let loop = AgentLoop(model: model, tools: BigTools(output: big), sensors: Quiet(), system: "s", compactor: slimmer,
                             events: events)
        let session = try makeSession()
        let outcome = try await loop.run(session, opening: Self.opening)
        #expect(outcome.finalText == "完成")
        #expect(model.requests.count == 3)
        func results(_ items: [ConversationItem]) -> [String] {
            items.compactMap { if case .toolResult(_, _, let r) = $0 { return r.detail } else { return nil } }
        }
        #expect(results(model.requests[1]) == [big]) // 被拒的那次带的是原文
        let resent = try #require(results(model.requests[2]).first)
        // 「完整内容见 #序号」指的是原结果那条事件的序号
        let full = try #require(session.events(of: "tool/result").first)
        #expect(resent.contains("完整内容见 #\(full.seq.value)"))
        #expect(resent.unicodeScalars.count < 6_000)
        // 短版是一条替换结果,盖住原结果那一条;原结果仍在日志里
        #expect(session.events(of: "tool/result").count == 2)
        #expect(session.events(of: "tool/result").last?.surfaceOp == .replace(startSeq: full.seq, endSeq: full.seq))
        #expect(session.loggedItems.contains(.toolResult(callID: "c1", name: "shell", result: .success(big))))
    }
}
