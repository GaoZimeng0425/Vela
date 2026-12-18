import Foundation
import Testing
import AgentCore
import SessionCore
@testable import Session

/// 主 Agent 的长期会话(ADR-0024 4.3、4.8;ADR-0033 第 11.1 节第 10 条:一场对话一条会话,不再换段换文件):
/// 日志只追加、重启原样接回,接回时补的崩溃收尾落在日志里。
@MainActor
@Suite("长期会话", .timeLimit(.minutes(1)))
struct LongSessionFlowTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`:这里说的是 provider 层那个(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage

    private static func makeFlow(_ model: LedgerScriptedModel, sessions: AgentSessions, tools: LedgerQuickTools = LedgerQuickTools(),
                                 compactor: any Compacting = NoCompaction()) -> MainAgentRunner {
        makeMainRunner(model, sessions: sessions, tools: tools, compactor: compactor)
    }

    @Test("接回时补的崩溃收尾(悬空调用的「已取消」结果)落在日志里;再接回只有这一条,不重复补")
    func fillerJournaledOnNextRun() async throws {
        let (sessions, root) = try tempSessions("filler")
        defer { try? FileManager.default.removeItem(at: root) }
        // 上次进程留下的半截轮:开场那句 + 带调用的回复,步还没关(调用的结果没入账)
        let half = try sessions.store.create("20200101-100000-aaaaaa",
                                             meta: SessionHeaderMeta(vela: VelaSessionHeader(kind: AgentSessions.dialogueKind, model: "glm")))
        try half.append(.turnStart(TurnStartData(turn: 1)))
        try half.append(.stepStart(StepStartData(turn: 1, step: 1)))
        try half.append(.userMessage(UserMessage(id: "typed:跑一下", content: [.text(TextBlock(text: "〔打字 · typed:跑一下〕\n用户说:「跑一下」"))],
                                                 source: .user)), surfaceOp: .append)
        try half.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 1,
            message: SessionCore.AssistantMessage(id: "a-half",
                                                  content: [.toolCall(ToolCallBlock(id: "c1", name: "shell", arguments: "{}"))],
                                                  source: ModelMessageSource(provider: "vela", model: "glm")),
            stream: [])), surfaceOp: .append)
        await sessions.retire(half)

        let flow = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "好")]), sessions: sessions)
        let restored = try #require(await sessions.latestDialogue())
        flow.restore(restored)
        await flow.run(typed: "接着说")
        let session = try #require(flow.session)
        let events = session.snapshotEvents()
        // 补的结果:一条带错误身份的工具结果,紧跟在发出调用的回复后面
        let fillers = events.filter { event in
            guard case .toolResult(let data) = event.data, data.message.toolCallId == "c1", data.error != nil else { return false }
            return true
        }
        #expect(fillers.count == 1)
        #expect(events.map(\.seq.value) == Array(0..<events.count))  // 序号连续:补收尾与接着的一轮顺排
        // 再接回(模拟再重启):落盘的字节与内存里一致,补的还是只有这一条
        try await sessions.store.flush(session)
        await sessions.retire(session)
        #expect(try await diskEvents(sessions, session.id) == events)
    }

    private static let goodDraft = CheckpointTemplate.sections.enumerated()
        .map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")

    @Test("瘦身短版的 #N 跨重启有效:事件序号不重新编号,短版指向的那条还是原文")
    func shortVersionSeqSurvivesRestart() async throws {
        let (sessions, root) = try tempSessions("slim-restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let big = String(repeating: "长", count: 9_000)
        let model = LedgerScriptedModel([AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
                                         AssistantMessage(text: "看完了")])
        let slimming = ToolResultSlimming(budget: ContextBudget(windowTokens: 6_000))
        let flow = Self.makeFlow(model, sessions: sessions, tools: LedgerQuickTools(output: big), compactor: slimming)
        await flow.run(typed: "看日志")
        let session = try #require(flow.session)
        let events = session.snapshotEvents()
        // 短版盖住了原结果(替换进来的那条),「完整内容见 #序号」是事件序号
        let short = try #require(events.compactMap { event -> String? in
            guard case .toolResult(let data) = event.data, case .replace = event.surfaceOp else { return nil }
            return SessionRequestAssembly.text(of: data.message.content)
        }.first)
        let seq = try #require(Int(short.split(separator: "#").last!.prefix { $0.isNumber }))
        #expect(events[seq].seq.value == seq)
        guard let event = events[safe: seq], case .toolResult(let original) = event.data, original.message.toolCallId == "c1" else {
            Issue.record("指向的不是 c1 的工具结果")
            return
        }
        #expect(SessionRequestAssembly.text(of: original.message.content) == big)
        // 重启按序号原样接回:落盘的字节与内存里一致,短版仍指向原文
        try await sessions.store.flush(session)
        await sessions.retire(session)
        let againEvents = try await diskEvents(sessions, session.id)
        #expect(againEvents == events)
        guard let againEvent = againEvents[safe: seq], case .toolResult(let originalAgain) = againEvent.data else {
            Issue.record("重启后指向的不是工具结果")
            return
        }
        #expect(SessionRequestAssembly.text(of: originalAgain.message.content) == big)
    }

    @Test("压缩在原日志上追加:开始、摘要、检查点(替换)、结束各一条,不再换新段(ADR-0033 第 11.1 节第 11 条);压缩后的第一次请求重记一条 series 请求头,重启接回接着说照常")
    func compactionAppendsInPlace() async throws {
        let (sessions, root) = try tempSessions("rotate")
        defer { try? FileManager.default.removeItem(at: root) }
        let long = String(repeating: "话", count: 1_200)
        let model = LedgerScriptedModel([AssistantMessage(text: "好")])
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: Self.goodDraft)]), modelName: "cheap")
        let flow = Self.makeFlow(model, sessions: sessions, compactor: compaction)
        for n in 1...6 { await flow.run(typed: "第\(n)句" + long) }
        let session = try #require(flow.session)
        let events = session.snapshotEvents()
        let types = events.map(\.type)
        let start = try #require(types.firstIndex(of: "compaction/start"))
        #expect(Array(types[start..<(start + 4)]) == ["compaction/start", "compaction/summary", "user/message", "compaction/end"],
                "\(types.suffix(from: start))")
        // 检查点是替换进面的那条 user/message,盖住被压的那一段
        guard case .userMessage = events[start + 2].data, case .replace? = events[start + 2].surfaceOp else {
            Issue.record("检查点应当是替换进面的 user/message")
            return
        }
        // 压缩之后的第一次请求重记请求配置(series),排在第一条回复之前
        let seriesIndex = try #require(events[start...].firstIndex { event in
            guard case .requestHeader(let data) = event.data else { return false }
            return data.reason == .series
        })
        let firstReply = events[start...].firstIndex { if case .assistantMessage = $0.data { return true } else { return false } }
        #expect(seriesIndex < (firstReply ?? .max))

        // 重启接回,接着再说一句照常:落盘的字节与内存里一致
        try await sessions.store.flush(session)
        await sessions.retire(session)
        let reborn = try AgentSessions(root: root) { _ in }
        #expect(try await diskEvents(reborn, session.id) == events)
        let reopened = try #require(await reborn.open(session.id))
        let again = Self.makeFlow(LedgerScriptedModel([AssistantMessage(text: "接着")]), sessions: reborn)
        again.restore(reopened)
        await again.run(typed: "还在吗")
        let continued = try #require(again.session)
        #expect(continued.userTexts.last == "〔打字 · typed:还在吗〕\n用户说:「还在吗」")
        #expect(continued.assistantTexts.last == "接着")
    }
}

extension Array {
    /// 越界给 nil 的下标(测试里按序号取事件用)
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// 把落盘的事件原样冷读回来(重启拼回的内容就是它;活会话的 `events(of:)` 走内存,
/// 接回的活日志末尾还会多一条生命周期的 session/end-seed 标记,这里要的是盘上的字节)
private func diskEvents(_ sessions: AgentSessions, _ id: String) async throws -> [SessionEvent] {
    let handle = try #require(await sessions.persistence?.open(id, access: .read))
    defer { Task { try? await handle.close() } }
    return try await handle.read(offset: nil, length: nil)
}
