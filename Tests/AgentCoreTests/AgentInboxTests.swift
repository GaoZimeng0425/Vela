import Foundation
import Testing
import TestWaits
import SessionCore
@testable import AgentCore

/// 收件口(ADR-0024 4.4):插队格在步边界被循环一次全收;排队格一轮做完一条开一轮。
/// 收件口是会话日志上的投影加一层命令外壳(ADR-0033 第 11.4 节):每次改动是一条 `agent/inbox/spliced`,读走是 claim,
/// 读进的每句各入账一条 `user/message`。命令外壳自己的行为在 `SessionCoreTests` 里测;这里测循环在步边界上怎么用它。
@Suite("AgentInbox", .timeLimit(.minutes(1)))
struct AgentInboxTests {

    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    // MARK: - 替身

    /// 按剧本回复;每次请求发出时(记下所见之后、回复之前)跑一次钩子,模拟「模型回话中有人插话」。
    final class HookedModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [AssistantMessage]
        private var seen: [[ConversationItem]] = []
        private let onRequest: @Sendable (Int) -> Void
        init(_ replies: [AssistantMessage], onRequest: @escaping @Sendable (Int) -> Void = { _ in }) {
            self.replies = replies
            self.onRequest = onRequest
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let (reply, n): (AssistantMessage, Int) = lock.withLock {
                seen.append(request.items)
                return (replies.count > 1 ? replies.removeFirst() : replies[0], seen.count)
            }
            let hook = onRequest
            return AsyncThrowingStream { continuation in
                continuation.yield(.textDelta("半"))
                hook(n)  // 回话说到一半时插话
                continuation.yield(.textDelta("截"))
                continuation.yield(.done(reply))
                continuation.finish()
            }
        }
        var requests: [[ConversationItem]] { lock.withLock { seen } }
    }

    /// 执行时跑一次钩子(模拟「工具执行中有人插话」)。
    final class HookedTools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        private let onExecute: @Sendable (String) -> Void
        init(onExecute: @escaping @Sendable (String) -> Void = { _ in }) { self.onExecute = onExecute }
        let specs = [ToolSpec(name: "open_app", description: "打开应用", parameters: [])]
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { calls.append(call.id) }
            onExecute(call.id)
            return .success("\(call.name) 完成")
        }
        var executed: [String] { lock.withLock { calls } }
    }

    struct QuietSensor: Sensing {
        func observe() async -> Observation { Observation(text: "屏幕") }
    }

    /// 记下每次检查时给模型的历史有几条;第一次检查时插一句话、并追加一条占位(验证「只追加」与「压缩期间到的插话发请求前收走」)。
    final class ProbeCompactor: Compacting, @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Int] = []
        let inbox: SessionCore.AgentInbox
        init(inbox: SessionCore.AgentInbox) { self.inbox = inbox }
        func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
            let first = lock.withLock { counts.append(session.modelItems.count); return counts.count == 1 }
            guard first else { return false }
            inbox.trySteer("用户说:「压缩时说的」", id: "during-compaction")
            try? session.append(.userMessage(UserMessage(id: "placeholder", content: [.text(TextBlock(text: "〔检查点占位〕"))],
                                                         source: .user)), surfaceOp: .append)
            return true
        }
        var checks: [Int] { lock.withLock { counts } }
    }

    private static func call(_ id: String) -> ToolCall { ToolCall(id: id, name: "open_app", args: ["name": "备忘录"]) }
    private static func said(_ text: String) -> ConversationItem { .user("用户说:「\(text)」") }
    private static func text(_ text: String) -> String { "用户说:「\(text)」" }
    private static let opening = [OpeningInput(id: nil, text: "用户说:「记一条」")]

    // MARK: - 循环里的步边界

    @Test("模型回话中打字:这次回话照常说完、整条入账;下一次请求带着这句话")
    func steerDuringReply() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let model = HookedModel([
            AssistantMessage(text: "先打开", calls: [Self.call("c1")]),
            AssistantMessage(text: "好了"),
        ], onRequest: { n in if n == 1 { inbox.trySteer(Self.text("顺便记一下"), id: "e1") } })
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s", inbox: inbox)
        let outcome = try await loop.run(world.session, opening: Self.opening)
        #expect(outcome.finalText == "好了")
        // 第一条回复完整入账(没有半截话),插话在它和它的工具结果之后
        let items = world.session.loggedItems
        #expect(items.contains(.assistant(AssistantMessage(text: "先打开", calls: [Self.call("c1")]))))
        let second = try #require(model.requests.dropFirst().first)
        #expect(second.contains(Self.said("顺便记一下")))
        let resultIndex = try #require(items.firstIndex { if case .toolResult = $0 { return true }; return false })
        let steerIndex = try #require(items.firstIndex(of: Self.said("顺便记一下")))
        #expect(resultIndex < steerIndex)
        // 读走的痕迹:收下是一条 splice,读走(claim)又是一条 splice,再加一条用户的话(带着收件口里那条的 id)
        #expect(world.session.events(of: "agent/inbox/spliced").count == 2)
        let read = world.session.events(of: "user/message").compactMap { event -> String? in
            if case .userMessage(let message) = event.data { return message.id }
            return nil
        }
        #expect(read.contains("e1"))
    }

    @Test("工具执行中打字:工具照常做完,下一步带上这句话")
    func steerDuringTool() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let tools = HookedTools(onExecute: { _ in inbox.trySteer(Self.text("换成记事本"), id: "e1") })
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c1")]), AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", inbox: inbox)
        _ = try await loop.run(world.session, opening: Self.opening)
        #expect(tools.executed == ["c1"])
        let second = try #require(model.requests.dropFirst().first)
        let tail = Array(second.suffix(3))
        #expect(tail[0] == .toolResult(callID: "c1", name: "open_app", result: .success("open_app 完成")))
        #expect(tail[1] == Self.said("换成记事本"))
        if case .observation = tail[2] {} else { Issue.record("插话之后应是这一步的新观察") }
    }

    @Test("插话永远不插在工具调用和它的结果中间(同批未执行的也先配对完)")
    func steerNeverSplitsCallAndResult() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let tools = HookedTools(onExecute: { _ in inbox.trySteer(Self.text("插"), id: "e1") })
        let model = HookedModel([
            AssistantMessage(text: "", calls: [Self.call("a"), Self.call("b")]),
            AssistantMessage(text: "好"),
        ])
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", inbox: inbox)
        _ = try await loop.run(world.session, opening: Self.opening)
        let items = world.session.loggedItems
        let steerIndex = try #require(items.firstIndex(of: Self.said("插")))
        let resultIndices = items.indices.filter { if case .toolResult = items[$0] { return true }; return false }
        #expect(resultIndices.count == 2)
        #expect(resultIndices.allSatisfy { $0 < steerIndex })
    }

    @Test("不再调工具但插队格里有话:这一轮不结束,下一步读它再收口")
    func turnContinuesWhileSteerPending() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let model = HookedModel([AssistantMessage(text: "做完了"), AssistantMessage(text: "也记上了")],
                                onRequest: { n in if n == 1 { inbox.trySteer(Self.text("再记一条"), id: "e1") } })
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s", inbox: inbox)
        let outcome = try await loop.run(world.session, opening: Self.opening)
        #expect(outcome.finalText == "也记上了")
        #expect(model.requests.count == 2)
        #expect(model.requests[1].contains(Self.said("再记一条")))
        #expect(!inbox.hasSteer)
    }

    @Test("攒下的几句在一个步边界一次读完、按先后,不一句一请求")
    func batchReadAtOneBoundary() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let tools = HookedTools(onExecute: { _ in
            inbox.trySteer(Self.text("一"), id: "e1")
            inbox.trySteer(Self.text("二"), id: "e2")
        })
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c1")]), AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", inbox: inbox)
        _ = try await loop.run(world.session, opening: Self.opening)
        #expect(model.requests.count == 2)
        let second = model.requests[1]
        let i1 = try #require(second.firstIndex(of: Self.said("一")))
        let i2 = try #require(second.firstIndex(of: Self.said("二")))
        #expect(i1 + 1 == i2)
        // 读走的两句各入账一条,按先后,带着收件口里的 id
        let read = world.session.events(of: "user/message").compactMap { event -> String? in
            if case .userMessage(let message) = event.data, message.source == .user { return message.id }
            return nil
        }
        #expect(read.filter { $0.hasPrefix("e") } == ["e1", "e2"])
        #expect(try inbox.nextStep.isEmpty)
    }

    @Test("步数按这一轮计:插话接着数,到上限照常收口,没读的留在格里")
    func steerDoesNotResetStepCount() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let tools = HookedTools(onExecute: { id in inbox.trySteer(Self.text("又一句"), id: "e-\(id)") })
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c")])])
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", maxSteps: 2, inbox: inbox)
        let outcome = try await loop.run(world.session, opening: Self.opening)
        #expect(outcome.hitStepLimit)
        #expect(model.requests.count == 2)
        #expect(inbox.hasSteer)  // 最后一步执行中到的那句没读,交给运行器处置
    }

    @Test("压缩检查口在每个步边界被问一次;追加的条目入账;压缩期间到的插话在发请求前收走")
    func compactionHookAtBoundary() async throws {
        let world = try makeWorld()
        let compactor = ProbeCompactor(inbox: world.inbox)
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c1")]), AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s",
                             inbox: world.inbox, compactor: compactor)
        _ = try await loop.run(world.session, opening: Self.opening)
        #expect(compactor.checks.count == 2)
        #expect(compactor.checks[1] > compactor.checks[0])  // 第二次拿到的是追加后的历史
        let first = try #require(model.requests.first)
        #expect(Array(first.prefix(3)) == [.user("用户说:「记一条」"), .user("〔检查点占位〕"), Self.said("压缩时说的")])
    }

    @Test("最后一步模型已收口、插队格里还有话:不算到步数上限,那批话留给运行器另开一轮")
    func lastStepConcludedIsNotStepLimit() async throws {
        let world = try makeWorld()
        let inbox = world.inbox
        let model = HookedModel([AssistantMessage(text: "做完了")],
                                onRequest: { _ in inbox.trySteer(Self.text("再说一句"), id: "e1") })
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s", maxSteps: 1, inbox: inbox)
        let outcome = try await loop.run(world.session, opening: Self.opening)
        #expect(!outcome.hitStepLimit)
        #expect(outcome.finalText == "做完了")
        let pending = try inbox.nextStep.map(\.id)
        #expect(pending == ["e1"])  // 挪去排队格是运行器的事
    }

    @Test("压缩检查期间被停止:不再收第二次插队格,以打断收尾")
    func cancelledDuringCompaction() async throws {
        struct CancellingCompactor: Compacting {
            func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
        }
        let world = try makeWorld()
        let model = HookedModel([AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s",
                             inbox: world.inbox, compactor: CancellingCompactor())
        try world.inbox.steer(Self.text("先到的"), id: "e1")
        let task = Task { try await loop.run(world.session, opening: Self.opening) }
        // 第一次收插队格在压缩前已读走 e1;压缩期间取消 → 不发请求
        do {
            _ = try await TestWaits.result(task)
            Issue.record("应当被打断")
        } catch let aborted as LoopAborted {
            #expect(aborted.underlying is CancellationError)
            #expect(model.requests.isEmpty)
        }
    }

    @Test("压缩口追加的替换条目在日志里是一条带替换标记的消息,原条目仍在;给模型的历史里短版顶替了开场那句")
    func compactionReplacementLogged() async throws {
        struct ReplacingCompactor: Compacting {
            func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
                (try? replaceFirstUserMessage(in: session, with: "〔短版〕")) ?? false
            }
        }
        let model = HookedModel([AssistantMessage(text: "好")])
        let session = try makeSession()
        _ = try await AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s",
                                compactor: ReplacingCompactor()).run(session, opening: Self.opening)
        #expect(model.requests.count == 1)
        #expect(model.requests.first?.first == .user("〔短版〕"))  // 给模型的历史里顶替了开场那句
        #expect(session.loggedItems.first == .user("用户说:「记一条」"))  // 原条目仍在日志里
        let short = session.events(of: "user/message").first { event in
            if case .userMessage(let message) = event.data { return SessionRequestAssembly.text(of: message.content) == "〔短版〕" }
            return false
        }
        let openingSeq = try SessionSeq(2)  // 第 0 条轮开始、第 1 条系统提示词、第 2 条开场那句
        #expect(short?.surfaceOp == .replace(startSeq: openingSeq, endSeq: openingSeq))
    }

    @Test("没有收件口:行为与原来一致(默认不压缩、不读插话)")
    func noInboxUnchanged() async throws {
        let model = HookedModel([AssistantMessage(text: "好")])
        let session = try makeSession()
        _ = try await AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s").run(session, opening: Self.opening)
        #expect(session.loggedItems.count == 3)  // 开场那句 + 这一步的观察 + 回复
    }
}
