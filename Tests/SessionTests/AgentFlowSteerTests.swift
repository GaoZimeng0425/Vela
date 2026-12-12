import Foundation
import Testing
import AgentCore
@testable import Session
import Transcriber
import StatusSurface

/// AgentFlow 的插队与排队(ADR-0024 4.4,先落在现有的单 agent 上):
/// 对话窗口打字进收件口、不打断;手动停止作废;到步数上限不清;崩溃后没读的标「未处理」不自动跑。
@MainActor
@Suite("AgentFlow 插队")
struct AgentFlowSteerTests {
    // MARK: - 替身

    private struct SilentTranscriber: Transcribing {
        func begin() async throws -> AsyncStream<PartialTranscript> { AsyncStream { $0.finish() } }
        func endAndFinalize() async throws -> FinalTranscript { FinalTranscript(text: "", degraded: false) }
    }

    /// 按剧本回复,记下每次请求的条目。
    private final class ScriptedModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [AssistantMessage]
        private var seen: [[ConversationItem]] = []
        init(_ replies: [AssistantMessage]) { self.replies = replies }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let reply = lock.withLock {
                seen.append(request.items)
                return replies.count > 1 ? replies.removeFirst() : replies[0]
            }
            return AsyncThrowingStream {
                $0.yield(.done(reply))
                $0.finish()
            }
        }
        var requests: [[ConversationItem]] { lock.withLock { seen } }
    }

    /// 执行时挂住,直到测试放行或任务被取消(模拟「工具正在执行」)。
    private final class BlockingTools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var running = 0
        private var released = false
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { running += 1 }
            while !lock.withLock({ released }) {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            }
            return .success("做完了")
        }
        var started: Int { lock.withLock { running } }
        func release() { lock.withLock { released = true } }
    }

    private struct QuietSensor: Sensing {
        func observe() async -> Observation { Observation(text: "屏幕") }
    }

    private final class SilentPanel: StatusPresenting, @unchecked Sendable {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }

    private static func tool(_ id: String) -> AssistantMessage {
        AssistantMessage(text: "", calls: [ToolCall(id: id, name: "open_app", args: ["name": "微信"])])
    }

    private static func makeFlow(model: ScriptedModel, tools: BlockingTools, journal: SessionJournal, feed: ChatFeed,
                                 maxSteps: Int = 5) -> AgentFlow {
        AgentFlow(transcriber: SilentTranscriber(), model: model, tools: tools, sensors: QuietSensor(), status: SilentPanel(),
                  maxSteps: maxSteps, journal: journal, feed: feed)
    }

    private static func tempJournal() -> SessionJournal {
        SessionJournal(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-steertest-\(UUID().uuidString)"))
    }

    private static func entries(_ journal: SessionJournal) throws -> [JournalEntry] {
        let names = try FileManager.default.contentsOfDirectory(atPath: journal.directory.path).filter { $0.hasSuffix(".jsonl") }.sorted()
        return try names.flatMap { try SessionJournal.readLines(journal.directory.appendingPathComponent($0)).map(\.entry) }
    }

    private static func settle(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private static func message(_ feed: ChatFeed, _ text: String) -> ChatFeed.Message? {
        feed.messages.first { $0.kind == .user(text, .text) }
    }

    // MARK: - 用例

    @Test("运行中打字:进插队格、上屏标「待处理」、不打断工具;下一步带上并去掉标记;账上旁注与条目对得上")
    func steerDuringRun() async throws {
        let model = ScriptedModel([Self.tool("c1"), AssistantMessage(text: "好")])
        let tools = BlockingTools()
        let journal = Self.tempJournal()
        let feed = ChatFeed()
        let flow = Self.makeFlow(model: model, tools: tools, journal: journal, feed: feed)
        #expect(!flow.steer(typed: "空闲时"))  // 没有在跑的运行:不进格,由调用方开新一轮
        let run = Task { await flow.run(typed: "打开微信") }
        await Self.settle { tools.started == 1 }
        #expect(flow.steer(typed: "顺便看看消息"))
        #expect(Self.message(feed, "顺便看看消息")?.mark == .pending)
        tools.release()
        await run.value

        #expect(model.requests.count == 2)
        let second = try #require(model.requests.last)
        #expect(second.suffix(2).first == .user("用户说:「顺便看看消息」"))  // 工具结果之后、新观察之前
        #expect(Self.message(feed, "顺便看看消息")?.mark == nil)
        #expect(!flow.steer(typed: "收尾之后"))
        await Self.settle { ((try? Self.entries(journal)) ?? []).contains { if case .inboxNote = $0 { return true }; return false } }
        let all = try Self.entries(journal)
        let note = try #require(all.compactMap { if case .inboxNote(let n) = $0 { return n } else { return nil } }.first)
        #expect(note.slot == .steer)
        #expect(note.text == "用户说:「顺便看看消息」")
        let readIDs = all.compactMap { if case .item(let r) = $0 { return r.inboxId } else { return nil } }
        #expect(readIDs == [note.id])
    }

    @Test("手动停止:两格清空、标「未处理」;之后来的输入照常开始新一轮")
    func stopVoidsInbox() async throws {
        let model = ScriptedModel([Self.tool("c1"), AssistantMessage(text: "好")])
        let tools = BlockingTools()
        let journal = Self.tempJournal()
        let feed = ChatFeed()
        let flow = Self.makeFlow(model: model, tools: tools, journal: journal, feed: feed)
        let run = Task { await flow.run(typed: "打开微信") }
        await Self.settle { tools.started == 1 }
        #expect(flow.steer(typed: "还有这个"))
        run.cancel()
        #expect(!flow.steer(typed: "停止之后"))  // 取消那一刻收件口就关了
        await run.value
        #expect(Self.message(feed, "还有这个")?.mark == .unprocessed)
        #expect(model.requests.count == 1)  // 作废的话没被发出去
        let readIDs = try Self.entries(journal).compactMap { if case .item(let r) = $0 { return r.inboxId } else { return nil } }
        #expect(readIDs.isEmpty)

        tools.release()
        await flow.run(typed: "重新来")  // 停止之后照常开始新的运行
        #expect(model.requests.count == 2)
        #expect(model.requests.last?.contains(.user("用户说:「重新来」")) == true)
    }

    @Test("到步数上限:两格不清,没读的话照常开新一轮(步数从 0 数起),消息列表标明到上限了")
    func stepLimitKeepsInbox() async throws {
        let model = ScriptedModel([Self.tool("c1"), AssistantMessage(text: "收到补充")])
        let tools = BlockingTools()
        let journal = Self.tempJournal()
        let feed = ChatFeed()
        let flow = Self.makeFlow(model: model, tools: tools, journal: journal, feed: feed, maxSteps: 1)
        let run = Task { await flow.run(typed: "打开微信") }
        await Self.settle { tools.started == 1 }
        #expect(flow.steer(typed: "补一句"))
        tools.release()
        await run.value

        #expect(model.requests.count == 2)  // 上限 1 步:插话没在原来那轮读到,另开一轮
        #expect(model.requests[1].last != nil)
        #expect(model.requests[1].contains(.user("用户说:「补一句」")))
        #expect(feed.messages.contains { $0.kind == .notice("到步数上限了") })
        #expect(feed.messages.last?.kind == .assistant("收到补充"))
        #expect(Self.message(feed, "补一句")?.mark == nil)
        let readIDs = try Self.entries(journal).compactMap { if case .item(let r) = $0 { return r.inboxId } else { return nil } }
        #expect(readIDs.count == 1)
    }

    @Test("崩溃重启:进了格却没读的输入在消息列表标「未处理」,不自动跑")
    func crashLeavesUnreadMarked() async throws {
        let journal = Self.tempJournal()
        let tape = await journal.open(.init(kind: .agent, input: "text"))
        await tape.record(.item(ItemRecord(item: .user("用户说:「打开微信」"))))
        await tape.record(.inboxNote(.init(id: "e1", slot: .steer, text: "用户说:「已经读到的」")))
        await tape.record(.item(ItemRecord(item: .user("用户说:「已经读到的」"), inboxId: "e1")))
        await tape.record(.inboxNote(.init(id: "e2", slot: .steer, text: "用户说:「还没读到」", source: .text)))
        await tape.record(.inboxNote(.init(id: "e2", slot: .followUp, text: "用户说:「还没读到」", source: .text)))  // 同一事件只算一条
        await tape.record(.item(ItemRecord(item: .assistant(AssistantMessage(text: "在开")))))
        // 没有 session-end:进程在这里崩了

        let model = ScriptedModel([AssistantMessage(text: "不该被调用")])
        let feed = ChatFeed()
        _ = Self.makeFlow(model: model, tools: BlockingTools(), journal: journal, feed: feed)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.requests.isEmpty)
        #expect(feed.messages.map(\.kind).suffix(2) == [.assistant("在开"), .user("还没读到", .text)])
        #expect(feed.messages.last?.mark == .unprocessed)
        #expect(feed.messages.filter { $0.mark != nil }.count == 1)
    }

    // MARK: - 评审补充

    /// 每次请求先在主线程跑一段钩子(可在这里插话),再按剧本回复或抛错。
    private final class StepModel: LanguageModel, @unchecked Sendable {
        enum Step { case reply(AssistantMessage), fail(Error) }
        private let lock = NSLock()
        private var steps: [Step]
        private var seen: [[ConversationItem]] = []
        private let hook: @MainActor @Sendable (Int) -> Void
        init(_ steps: [Step], hook: @escaping @MainActor @Sendable (Int) -> Void = { _ in }) {
            self.steps = steps
            self.hook = hook
        }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let (step, n): (Step, Int) = lock.withLock {
                seen.append(request.items)
                return (steps.count > 1 ? steps.removeFirst() : steps[0], seen.count)
            }
            let hook = self.hook
            return AsyncThrowingStream { continuation in
                Task {
                    await hook(n)
                    switch step {
                    case .reply(let message):
                        continuation.yield(.done(message))
                        continuation.finish()
                    case .fail(let error):
                        continuation.finish(throwing: error)
                    }
                }
            }
        }
        var requests: [[ConversationItem]] { lock.withLock { seen } }
    }

    /// 每个工具都要放行的门控。
    private struct ConfirmAll: GateKeeping {
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict { .confirm(ruleID: "test", reason: "测试拦截") }
    }

    /// 一出待放行就自动点「放行」的面板。
    private final class ApprovingPanel: StatusPresenting, @unchecked Sendable {
        var onGateDecision: (@MainActor (Bool) -> Void)?
        func show(_ phase: SessionPhase) {
            if case .executing(_, true) = phase { Task { @MainActor in self.onGateDecision?(true) } }
        }
        func showHeard(_ text: String?) {}
    }

    private struct Boom: Error {}

    @Test("出错的一轮之后,排队的那一轮接着这次运行的账:带着开场那句与已读的插话,不当新对话、不清放行记忆")
    func failedTurnKeepsLedger() async throws {
        let journal = Self.tempJournal()
        let feed = ChatFeed()
        let tools = BlockingTools()
        var flowRef: AgentFlow?
        let model = StepModel([.reply(Self.tool("c1")), .fail(Boom()), .reply(AssistantMessage(text: "接着做"))]) { n in
            if n == 2 { _ = flowRef?.steer(typed: "插话二") }  // 第二次请求时插话,随后模型出错
        }
        let flow = AgentFlow(transcriber: SilentTranscriber(), model: model, tools: tools, sensors: QuietSensor(),
                             status: ApprovingPanel(), gate: ConfirmAll(), maxSteps: 5,
                             approvalAndTaskStateResetWindow: -1,  // 跨运行一律清放行:第二轮若走这道判定就会清掉放行记忆
                             journal: journal, feed: feed)
        flowRef = flow
        let run = Task { await flow.run(typed: "打开微信") }
        await Self.settle { tools.started == 1 }
        #expect(flow.steer(typed: "插话一"))
        tools.release()
        await run.value

        #expect(model.requests.count == 3)
        let third = try #require(model.requests.last)
        #expect(third.contains(.user("用户说:「打开微信」")))
        #expect(third.contains(.user("用户说:「插话一」")))
        #expect(third.contains(.user("用户说:「插话二」")))
        #expect(feed.messages.last?.kind == .assistant("接着做"))
        #expect(!feed.messages.contains { $0.kind == .notice("新对话") })
        let end = try #require(try Self.entries(journal).compactMap { if case .sessionEnd(let e) = $0 { return e } else { return nil } }.last)
        #expect(end.outcome == .failed)  // 记这一场里最重的那一轮
        #expect(end.grantedRules == ["test"])  // 放行记忆没被清掉
        // 重启:出错收尾的这一场照样当延续起点
        let seed = try #require(journal.restoreLedger())
        #expect(seed.conversation.items.contains(.user("用户说:「插话二」")))
    }

    @Test("模型自己抛出的取消不算手动停止:格里的照常开下一轮")
    func selfThrownCancellationDoesNotVoid() async throws {
        let journal = Self.tempJournal()
        let feed = ChatFeed()
        var flowRef: AgentFlow?
        let model = StepModel([.fail(CancellationError()), .reply(AssistantMessage(text: "好"))]) { n in
            if n == 1 { _ = flowRef?.steer(typed: "还在吗") }
        }
        let flow = AgentFlow(transcriber: SilentTranscriber(), model: model, tools: BlockingTools(), sensors: QuietSensor(),
                             status: SilentPanel(), journal: journal, feed: feed)
        flowRef = flow
        await flow.run(typed: "打开微信")
        #expect(model.requests.count == 2)
        #expect(model.requests[1].contains(.user("用户说:「还在吗」")))
        #expect(Self.message(feed, "还在吗")?.mark == nil)
    }

    private struct PassAll: GateKeeping {
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict { .pass }
    }

    @Test("开场走了改写快路径:排队那一轮的请求里不含那条改写指令(它没被循环回答)")
    func rewriteDropsInstructionFromLedger() async throws {
        let tools = BlockingTools()
        let feed = ChatFeed()
        let model = StepModel([.reply(AssistantMessage(text: "改好的文字")), .reply(AssistantMessage(text: "好"))])
        let flow = AgentFlow(transcriber: SilentTranscriber(), model: model, tools: tools, sensors: QuietSensor(),
                             status: SilentPanel(), gate: PassAll(), selectedText: { "原来的文字" },
                             journal: Self.tempJournal(), feed: feed)
        let run = Task { await flow.run(typed: "改短一点") }
        await Self.settle { tools.started == 1 }  // 改写结果正在写回选区
        #expect(flow.steer(typed: "再打开微信"))
        tools.release()
        await run.value
        #expect(model.requests.count == 2)
        let second = try #require(model.requests.last)
        #expect(second.contains(.user("用户说:「再打开微信」")))
        #expect(!second.contains(.user("用户说:「改短一点」")))
    }

    @Test("模型请求出错的那一场照样留在账上:下一场接着它;重启读回的账与运行期逐条相同")
    func modelErrorKeptOnLedger() async throws {
        let model = StepModel([.fail(Boom()), .reply(AssistantMessage(text: "好"))])
        let journal = Self.tempJournal()
        let flow = AgentFlow(transcriber: SilentTranscriber(), model: model, tools: BlockingTools(), sensors: QuietSensor(),
                             status: SilentPanel(), journal: journal, feed: ChatFeed())
        await flow.run(typed: "坏的那句")
        await flow.run(typed: "好的那句")
        let second = try #require(model.requests.last)
        #expect(second.contains(.user("用户说:「好的那句」")))
        #expect(second.contains(.user("用户说:「坏的那句」")))
        let restarted = AgentFlow(transcriber: SilentTranscriber(), model: model, tools: BlockingTools(), sensors: QuietSensor(),
                                  status: SilentPanel(), journal: journal, feed: ChatFeed())
        #expect(restarted.lastLog == flow.lastLog, "\(String(describing: restarted.lastLog?.entries.map(\.seq))) vs \(String(describing: flow.lastLog?.entries.map(\.seq)))")
    }
}
