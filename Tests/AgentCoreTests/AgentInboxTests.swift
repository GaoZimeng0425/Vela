import Foundation
import Testing
@testable import AgentCore

/// 收件口(ADR-0024 4.4):插队格在步边界被循环一次全收;排队格一轮做完一条开一轮。
@Suite("AgentInbox")
struct AgentInboxTests {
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

    /// 记下每次检查时账上的条数;第一次检查时插一句话、并追加一条占位(验证「只追加」与「压缩期间到的插话发请求前收走」)。
    final class ProbeCompactor: Compacting, @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Int] = []
        let inbox: AgentInbox
        init(inbox: AgentInbox) { self.inbox = inbox }
        func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
            let first = lock.withLock { counts.append(ledger.items.count); return counts.count == 1 }
            guard first else { return ledger }
            inbox.steer(InboxMessage(id: "during-compaction", text: "用户说:「压缩时说的」"))
            return ledger.appending(.user("〔检查点占位〕"))
        }
        var checks: [Int] { lock.withLock { counts } }
    }

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [LoopEvent] = []
        func add(_ e: LoopEvent) { lock.withLock { items.append(e) } }
        var all: [LoopEvent] { lock.withLock { items } }
    }

    private static func call(_ id: String) -> ToolCall { ToolCall(id: id, name: "open_app", args: ["name": "备忘录"]) }
    private static func said(_ text: String) -> ConversationItem { .user("用户说:「\(text)」") }
    private static func message(_ id: String, _ text: String) -> InboxMessage {
        InboxMessage(id: id, text: "用户说:「\(text)」")
    }
    private let start = Conversation(items: [.user("用户说:「记一条」")])

    // MARK: - 收件口本身

    @Test("排队格一条开一轮、先来后到;插队格的话留给那一轮的步边界")
    func nextTurnTakesOneFollowUp() {
        let inbox = AgentInbox()
        inbox.followUp(Self.message("f1", "一"))
        inbox.followUp(Self.message("f2", "二"))
        inbox.steer(Self.message("s1", "插"))
        #expect(inbox.takeNextTurn()?.map(\.id) == ["f1"])
        #expect(inbox.takeNextTurn()?.map(\.id) == ["f2"])
        #expect(inbox.takeNextTurn()?.map(\.id) == ["s1"])  // 排队格空了,一轮结束后才到的插话整批开一轮
        #expect(inbox.takeNextTurn() == nil)
    }

    @Test("两格都空:取下一轮的同时关上,之后来的输入被拒(由调用方开新运行)")
    func emptyNextTurnCloses() {
        let inbox = AgentInbox()
        #expect(inbox.takeNextTurn() == nil)
        #expect(!inbox.steer(Self.message("late", "晚到")))
        #expect(!inbox.followUp(Self.message("late2", "晚到")))
        #expect(inbox.discardAll().isEmpty)
    }

    @Test("手动停止:关上、两格清空,交回作废的(先插队后排队)")
    func stopVoidsBothSlots() {
        let inbox = AgentInbox()
        inbox.followUp(Self.message("f", "排"))
        inbox.steer(Self.message("s", "插"))
        #expect(inbox.discardAll().map(\.id) == ["s", "f"])
        #expect(inbox.discardAll().isEmpty)
        #expect(!inbox.steer(Self.message("after", "停止之后")))
    }

    @Test("到步数上限:插队格没读的挪到排队格末尾,两格都不清")
    func stepLimitMovesSteerToFollowUpEnd() {
        let inbox = AgentInbox()
        inbox.followUp(Self.message("f", "排"))
        inbox.steer(Self.message("s1", "插一"))
        inbox.steer(Self.message("s2", "插二"))
        inbox.moveSteerToFollowUp()
        #expect(!inbox.hasSteer)
        #expect(inbox.takeNextTurn()?.map(\.id) == ["f"])
        #expect(inbox.takeNextTurn()?.map(\.id) == ["s1"])
        #expect(inbox.takeNextTurn()?.map(\.id) == ["s2"])
    }

    @Test("关上后格里已有的不动(取消时先关,收尾时再清)")
    func closeKeepsContents() {
        let inbox = AgentInbox()
        inbox.steer(Self.message("s", "插"))
        inbox.close()
        #expect(!inbox.steer(Self.message("x", "被拒")))
        #expect(inbox.discardAll().map(\.id) == ["s"])
    }

    // MARK: - 循环里的步边界

    @Test("模型回话中打字:这次回话照常说完、整条入账;下一次请求带着这句话")
    func steerDuringReply() async throws {
        let inbox = AgentInbox()
        let model = HookedModel([
            AssistantMessage(text: "先打开", calls: [Self.call("c1")]),
            AssistantMessage(text: "好了"),
        ], onRequest: { n in if n == 1 { inbox.steer(Self.message("e1", "顺便记一下")) } })
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s", inbox: inbox)
        let outcome = try await loop.run(start)
        #expect(outcome.finalText == "好了")
        // 第一条回复完整入账(没有半截话),插话在它和它的工具结果之后
        let items = outcome.conversation.items
        #expect(items.contains(.assistant(AssistantMessage(text: "先打开", calls: [Self.call("c1")]))))
        let second = try #require(model.requests.dropFirst().first)
        #expect(second.contains(Self.said("顺便记一下")))
        let resultIndex = try #require(items.firstIndex { if case .toolResult = $0 { return true }; return false })
        let steerIndex = try #require(items.firstIndex(of: Self.said("顺便记一下")))
        #expect(resultIndex < steerIndex)
    }

    @Test("工具执行中打字:工具照常做完,下一步带上这句话")
    func steerDuringTool() async throws {
        let inbox = AgentInbox()
        let tools = HookedTools(onExecute: { _ in inbox.steer(Self.message("e1", "换成记事本")) })
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c1")]), AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", inbox: inbox)
        _ = try await loop.run(start)
        #expect(tools.executed == ["c1"])
        let second = try #require(model.requests.dropFirst().first)
        let tail = Array(second.suffix(3))
        #expect(tail[0] == .toolResult(callID: "c1", name: "open_app", result: .success("open_app 完成")))
        #expect(tail[1] == Self.said("换成记事本"))
        if case .observation = tail[2] {} else { Issue.record("插话之后应是这一步的新观察") }
    }

    @Test("插话永远不插在工具调用和它的结果中间(同批未执行的也先配对完)")
    func steerNeverSplitsCallAndResult() async throws {
        let inbox = AgentInbox()
        let tools = HookedTools(onExecute: { _ in inbox.steer(Self.message("e1", "插")) })
        let model = HookedModel([
            AssistantMessage(text: "", calls: [Self.call("a"), Self.call("b")]),
            AssistantMessage(text: "好"),
        ])
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", inbox: inbox)
        let items = try await loop.run(start).conversation.items
        let steerIndex = try #require(items.firstIndex(of: Self.said("插")))
        let resultIndices = items.indices.filter { if case .toolResult = items[$0] { return true }; return false }
        #expect(resultIndices.count == 2)
        #expect(resultIndices.allSatisfy { $0 < steerIndex })
    }

    @Test("不再调工具但插队格里有话:这一轮不结束,下一步读它再收口")
    func turnContinuesWhileSteerPending() async throws {
        let inbox = AgentInbox()
        let model = HookedModel([AssistantMessage(text: "做完了"), AssistantMessage(text: "也记上了")],
                                onRequest: { n in if n == 1 { inbox.steer(Self.message("e1", "再记一条")) } })
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s", inbox: inbox)
        let outcome = try await loop.run(start)
        #expect(outcome.finalText == "也记上了")
        #expect(model.requests.count == 2)
        #expect(model.requests[1].contains(Self.said("再记一条")))
        #expect(!inbox.hasSteer)
    }

    @Test("攒下的几句在一个步边界一次读完、按先后,不一句一请求;读走报 inputRead 而不是 appended")
    func batchReadAtOneBoundary() async throws {
        let inbox = AgentInbox()
        let tools = HookedTools(onExecute: { _ in
            inbox.steer(Self.message("e1", "一"))
            inbox.steer(Self.message("e2", "二"))
        })
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c1")]), AssistantMessage(text: "好")])
        let events = Events()
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", inbox: inbox)
        _ = try await loop.run(start) { events.add($0) }
        #expect(model.requests.count == 2)
        let second = model.requests[1]
        let i1 = try #require(second.firstIndex(of: Self.said("一")))
        let i2 = try #require(second.firstIndex(of: Self.said("二")))
        #expect(i1 + 1 == i2)
        let read = events.all.compactMap { if case .inputRead(let m, _) = $0 { return m.id } else { return nil } }
        #expect(read == ["e1", "e2"])
        let appendedUsers = events.all.filter { if case .appended(let entry) = $0, case .user? = entry.item { return true }; return false }
        #expect(appendedUsers.isEmpty)
    }

    @Test("步数按这一轮计:插话接着数,到上限照常收口,没读的留在格里")
    func steerDoesNotResetStepCount() async throws {
        let inbox = AgentInbox()
        let tools = HookedTools(onExecute: { id in inbox.steer(Self.message("e-\(id)", "又一句")) })
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c")])])
        let loop = AgentLoop(model: model, tools: tools, sensors: QuietSensor(), system: "s", maxSteps: 2, inbox: inbox)
        let outcome = try await loop.run(start)
        #expect(outcome.hitStepLimit)
        #expect(model.requests.count == 2)
        #expect(inbox.hasSteer)  // 最后一步执行中到的那句没读,交给运行器处置
    }

    @Test("压缩检查口在每个步边界被问一次;追加的条目入账;压缩期间到的插话在发请求前收走")
    func compactionHookAtBoundary() async throws {
        let inbox = AgentInbox()
        let compactor = ProbeCompactor(inbox: inbox)
        let model = HookedModel([AssistantMessage(text: "", calls: [Self.call("c1")]), AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s",
                             inbox: inbox, compactor: compactor)
        _ = try await loop.run(start)
        #expect(compactor.checks.count == 2)
        #expect(compactor.checks[1] > compactor.checks[0])  // 第二次拿到的是追加后的账
        let first = try #require(model.requests.first)
        #expect(Array(first.prefix(3)) == [.user("用户说:「记一条」"), .user("〔检查点占位〕"), Self.said("压缩时说的")])
    }

    @Test("最后一步模型已收口、插队格里还有话:不算到步数上限,那批话留给运行器另开一轮")
    func lastStepConcludedIsNotStepLimit() async throws {
        let inbox = AgentInbox()
        let model = HookedModel([AssistantMessage(text: "做完了")],
                                onRequest: { _ in inbox.steer(Self.message("e1", "再说一句")) })
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s", maxSteps: 1, inbox: inbox)
        let outcome = try await loop.run(start)
        #expect(!outcome.hitStepLimit)
        #expect(outcome.finalText == "做完了")
        #expect(inbox.takeNextTurn()?.map(\.id) == ["e1"])
    }

    @Test("压缩检查期间被停止:不再收第二次插队格,以打断收尾")
    func cancelledDuringCompaction() async throws {
        final class CancellingCompactor: Compacting, @unchecked Sendable {
            func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
                withUnsafeCurrentTask { $0?.cancel() }
                return ledger
            }
        }
        let inbox = AgentInbox()
        let model = HookedModel([AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s",
                             inbox: inbox, compactor: CancellingCompactor())
        inbox.steer(Self.message("e1", "先到的"))
        let task = Task { try await loop.run(start) }
        // 第一次收插队格在压缩前已读走 e1;压缩期间取消 → 不发请求
        do {
            _ = try await task.value
            Issue.record("应当被打断")
        } catch let aborted as LoopAborted {
            #expect(aborted.underlying is CancellationError)
            #expect(model.requests.isEmpty)
        }
    }

    @Test("压缩口追加的替换条目按序号报 compactionAppended(带标记,不当普通条目报),不进原样投影")
    func compactionReplacementReported() async throws {
        final class ReplacingCompactor: Compacting, @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
                guard lock.withLock({ defer { done = true }; return !done }) else { return ledger }
                return (try? ledger.appendingReplacement(.user("〔短版〕"), covering: [1])) ?? ledger
            }
        }
        let events = Events()
        let model = HookedModel([AssistantMessage(text: "好")])
        let loop = AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s",
                             compactor: ReplacingCompactor())
        let outcome = try await loop.run(start) { events.add($0) }
        let appended = events.all.compactMap { if case .appended(let entry) = $0 { return entry.item } else { return nil } }
        #expect(!appended.contains(.user("〔短版〕")))
        let replaced = events.all.compactMap { if case .compactionAppended(let entry) = $0 { return entry } else { return nil } }
        #expect(replaced == [LedgerEntry(seq: 2, kind: .item(.user("〔短版〕"), .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 1)))])
        #expect(model.requests.count == 1)
        #expect(model.requests.first?.first == .user("〔短版〕"))  // 模型视图里顶替了开场那句
        #expect(outcome.conversation.items.first == .user("用户说:「记一条」"))  // 原样投影不变
    }

    @Test("没有收件口:行为与原来一致(默认不压缩、不读插话)")
    func noInboxUnchanged() async throws {
        let model = HookedModel([AssistantMessage(text: "好")])
        let outcome = try await AgentLoop(model: model, tools: HookedTools(), sensors: QuietSensor(), system: "s").run(start)
        #expect(outcome.conversation.items.count == 3)
    }
}
