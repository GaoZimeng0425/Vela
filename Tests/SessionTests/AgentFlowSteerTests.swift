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
        await tape.record(.inboxNote(.init(id: "e2", slot: .steer, text: "用户说:「还没读到」")))
        await tape.record(.item(ItemRecord(item: .assistant(AssistantMessage(text: "在开")))))
        // 没有 session-end:进程在这里崩了

        let model = ScriptedModel([AssistantMessage(text: "不该被调用")])
        let feed = ChatFeed()
        _ = Self.makeFlow(model: model, tools: BlockingTools(), journal: journal, feed: feed)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.requests.isEmpty)
        #expect(feed.messages.map(\.kind).suffix(2) == [.assistant("在开"), .user("还没读到", .voice)])
        #expect(feed.messages.last?.mark == .unprocessed)
        #expect(feed.messages.filter { $0.mark != nil }.count == 1)
    }
}
