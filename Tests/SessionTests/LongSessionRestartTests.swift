import Foundation
import Testing
import AgentCore
import SessionCore
@testable import Session

/// 重启接回的正确性(ADR-0024 4.8;ADR-0033 第 11.6 节):补的收尾不让链分叉;
/// 清理留最新一场对话,它收件口里没读的旁注照样在。
@MainActor
@Suite("长期会话·重启拼账", .timeLimit(.minutes(1)))
struct LongSessionRestartTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

    private static let call = ToolCall(id: "c1", name: "shell", args: [:])

    private static func makeFlow(_ model: LedgerScriptedModel, sessions: AgentSessions) -> MainAgentRunner {
        makeMainRunner(model, sessions: sessions)
    }

    /// 把落盘的事件原样冷读回来(重启拼回的内容就是它;活会话的 `events(of:)` 走内存,
    /// 接回的活日志末尾还会多一条生命周期的 session/end-seed 标记,这里要的是盘上的字节)
    private func diskEvents(_ sessions: AgentSessions, _ id: String) async throws -> [SessionEvent] {
        let handle = try #require(await sessions.persistence?.open(id, access: .read))
        defer { Task { try? await handle.close() } }
        return try await handle.read(offset: nil, length: nil)
    }

    /// 日志里 c1 的结果有几条、是否紧跟在发出 c1 的那条回复后面。
    private static func filler(in events: [SessionEvent]) -> (count: Int, adjacent: Bool) {
        let results = events.filter { event in
            guard case .toolResult(let data) = event.data else { return false }
            return data.message.toolCallId == Self.call.id
        }
        let callEvent = events.first { event in
            guard case .assistantMessage(let data) = event.data else { return false }
            return data.message.content.contains { block in
                if case .toolCall(let block) = block { return block.id == Self.call.id }
                return false
            }
        }
        return (results.count, results.first.map { filler in
            guard let callEvent else { return false }
            return filler.seq.value == callEvent.seq.value + 1
        } ?? false)
    }

    /// 上次进程留下的半截轮:开场一句 + 带一条调用的回复,步没关(调用的结果没入账)。
    /// 建好、落盘、从登记处拿掉(模拟进程退出),接回时补收尾
    private static func makeHalfOpenTurn(_ sessions: AgentSessions, id: String, said: String) async throws {
        let session = try sessions.store.create(id, meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: AgentSessions.dialogueKind, model: "glm")))
        try session.append(.turnStart(TurnStartData(turn: 1)))
        try session.append(.stepStart(StepStartData(turn: 1, step: 1)))
        try session.append(.userMessage(UserMessage(id: "typed:\(said)", content: [.text(TextBlock(text: "〔打字 · typed:\(said)〕\n用户说:「\(said)」"))],
                                                    source: .user)), surfaceOp: .append)
        try session.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 1,
            message: SessionCore.AssistantMessage(id: "a-half",
                                                  content: [.toolCall(ToolCallBlock(id: Self.call.id, name: Self.call.name,
                                                                                    arguments: Self.call.arguments.encoded()))],
                                                  source: ModelMessageSource(provider: "vela", model: "glm")),
            stream: [])), surfaceOp: .append)
        await sessions.retire(session)
    }

    @Test("补「已取消」→ 连开两轮 → 重启:补的结果只一条、紧跟调用,日志与运行期逐条相同")
    func fillerDoesNotForkChain() async throws {
        let (sessions, root) = try tempSessions("rewrite-fork")
        defer { try? FileManager.default.removeItem(at: root) }
        try await Self.makeHalfOpenTurn(sessions, id: "20200101-100000-aaaaaa", said: "跑一下")
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let flow = Self.makeFlow(model, sessions: sessions)
        let restored = try #require(await sessions.latestDialogue())
        flow.restore(restored)
        await flow.run(typed: "改短一点")
        await flow.run(typed: "接着说")
        let session = try #require(flow.session)
        let events = session.snapshotEvents()
        try await sessions.store.flush(session)
        await sessions.retire(session)  // 放开写盘句柄
        // 重启接回:落盘的字节与内存里逐条相同(拼回的内容就是它)
        #expect(try await diskEvents(sessions, session.id) == events)
        let filler = Self.filler(in: events)
        #expect(filler.count == 1 && filler.adjacent)
        #expect(events.map(\.seq.value) == Array(0..<events.count))
    }

    @Test("清理:最新一场对话满了 30 天也留着,它收件口里没读的旁注照样在(ADR-0033 第 11.1 节第 11 条)")
    func pruneKeepsLatestDialogueAndItsUnread() async throws {
        let (sessions, root) = try tempSessions("unread-prune")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "20200101-100000-aaaaaa"
        let session = try sessions.store.create(id, meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: AgentSessions.dialogueKind)))
        let inbox = SessionCore.AgentInbox(session: session, handle: sessions.inboxHandle)
        try inbox.append(.nextStep, UserMessage(id: "x", content: [.text(TextBlock(text: "〔打字 · x〕\n用户说:「插话」"))], source: .user))
        try session.append(.userMessage(UserMessage(id: "typed:开场", content: [.text(TextBlock(text: "〔打字 · typed:开场〕\n用户说:「开场」"))],
                                                    source: .user)), surfaceOp: .append)
        await sessions.retire(session)
        let file = root.appendingPathComponent("\(id).jsonl")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: file.path)
        await sessions.prune(keepingDays: 30)
        #expect(FileManager.default.fileExists(atPath: file.path))
        // 没读的旁注折回来还在收件口里
        let events = try await sessions.events(of: id)
        #expect(AgentSessions.hasUnreadInbox(events))
    }
}
