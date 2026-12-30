import Foundation
import Testing
@testable import AgentCore
@testable import SessionCore

// 系统提示词变动在循环里的样子(ADR-0026 第 22 节):开头不动、更新追加在末尾,前缀断了才并回开头;
// 按日志复原的请求与发出的逐字相同。

@Suite("SystemPromptLoop", .timeLimit(.minutes(5)))
struct SystemPromptLoopTests {
    private let usage = TokenUsage(input: 100, output: 5)

    private func parts(_ catalog: String) -> [SystemPromptPart] {
        [SystemPromptPart(name: "正文", text: "你是助手。"), SystemPromptPart(name: "skill 目录", text: catalog)]
    }

    /// 跑一轮(新建循环,与运行器每轮的做法一样:状态只在日志里)
    private func turn(_ session: SessionLog, _ model: ScriptedLoopModel, _ catalog: String, tools: [String] = ["look"],
                      compactor: any Compacting = NoCompaction(), events: LoopEvents? = nil,
                      persisted: @escaping @Sendable (String) -> String = { $0 }) async throws {
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: tools), sensors: nil, systemParts: parts(catalog),
                             compactor: compactor, events: events, persistedText: persisted)
        _ = try await loop.run(session, opening: [OpeningInput(id: nil, text: "问 \(catalog)")])
    }

    private func model() -> ScriptedLoopModel {
        var beat = ScriptedBeat.say("好")
        beat.usage = usage
        return ScriptedLoopModel([beat])
    }

    private func reminders(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item in
            if case .user(let text) = item, text.hasPrefix("<system-reminder>") { text } else { nil }
        }
    }

    private func systemEvents(_ session: SessionLog) -> Int {
        session.events(of: "system/message").count
    }

    /// 一次压缩成功在日志上的样子:开始、摘要、检查点盖住第一句话到第一条回复、结束
    private func compactFirstExchange(_ session: SessionLog) throws {
        try Self.compact(session, covering: Array(try session.surface().nodes.dropFirst().prefix(2)))
    }

    private static func compact(_ session: SessionLog, covering covered: [SessionSeq]) throws {
        let first = try #require(covered.first), last = try #require(covered.last)
        let id = UUID().uuidString
        let start = try session.append(.compactionStart(CompactionStartData(compactionId: id, turn: nil)))
        let summary = try session.append(.compactionSummary(CompactionSummaryData(
            compactionId: id, summary: [.text(TextBlock(text: "摘要"))],
            shadowedRange: ShadowedRange(start: first, end: last), shadowedSeqs: covered,
            shadowedTokenCount: 1, provider: "vela", model: "m", rawOutput: [.text(TextBlock(text: "摘要"))], llmStreamCall: true)))
        try session.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: "摘要"))], source: .user)),
                           surfaceOp: .replace(startSeq: first, endSeq: last),
                           sourceEventSeqs: [start.seq, summary.seq] + covered)
        try session.append(.compactionEnd(CompactionEndData(compactionId: id, turn: nil)))
    }

    /// 一轮中途的压缩:在指定的那种时机,把开头之后直到追加的那条更新都盖掉
    private final class CoverUpdate: Compacting, @unchecked Sendable {
        private let lock = NSLock()
        private let reason: CompactionReason
        /// 前几次这种时机放过
        private var skipping: Int
        private var done = false
        init(at reason: CompactionReason, skipping: Int = 0) {
            self.reason = reason
            self.skipping = skipping
        }

        func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
            guard reason == self.reason else { return false }
            let skip = lock.withLock { () -> Bool in
                if done { return true }
                if skipping == 0 { return false }
                skipping -= 1
                return true
            }
            guard !skip else { return false }
            do {
                let surface = try session.surface()
                guard let update = surface.systemNodes.dropFirst().last(where: { !$0.isEmpty }),
                      let end = surface.nodes.firstIndex(of: update.seq) else { return false }
                try SystemPromptLoopTests.compact(session, covering: Array(surface.nodes[1...end]))
            } catch {
                Issue.record("测试压缩口追加替换失败:\(error)")
                return false
            }
            lock.withLock { done = true }
            return true
        }
    }

    /// 收尾再问一次(不带工具)
    private func wrappingUp() -> LoopEvents {
        let events = LoopEvents()
        events.on("收尾一问") { (_: TurnWillEnd) -> TurnEndDecision in .onceMore(tail: TailAddition(perStep: ["请写进展"])) }
        return events
    }

    @Test("步边界的压缩把追加的更新盖掉:紧接着发出的请求并回开头")
    func stepBoundaryCompactionRebuilds() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙", compactor: CoverUpdate(at: .stepBoundary))
        let last = try #require(model.requests.last)
        #expect(last.system == "你是助手。乙")
        #expect(reminders(last).isEmpty)
        #expect(try restoredRequests(session) == model.requests)
    }

    @Test("接口报超长、强制压缩盖掉追加的更新:重发的请求并回开头")
    func overflowCompactionRebuilds() async throws {
        let session = try makeSession()
        let model = ScriptedLoopModel([.say("好"), .overflow, .say("好")])
        try await turn(session, model, "甲")
        try await turn(session, model, "乙", compactor: CoverUpdate(at: .contextOverflow))
        #expect(model.requests.count == 3)
        let last = try #require(model.requests.last)
        #expect(last.system == "你是助手。乙")
        #expect(reminders(last).isEmpty)
    }

    @Test("并回时先清空旧更新、最后写开头:中途断掉下次还认得出要重做")
    func clearsBeforeWritingHead() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙")
        try await turn(session, model, "丙")
        try await turn(session, model, "丙", tools: ["look", "click"])
        var cleared: [Int] = []
        var rewritten: [Int] = []
        for event in session.snapshotEvents() {
            guard case .systemMessage(let data) = event.data, case .replace = event.surfaceOp else { continue }
            if data.message.content.isEmpty { cleared.append(event.seq.value) } else { rewritten.append(event.seq.value) }
        }
        #expect(cleared.count == 2)
        #expect(rewritten.count == 1)
        #expect(cleared.allSatisfy { $0 < (rewritten.first ?? 0) })
    }

    @Test("清空写完、开头还没写就断了:下次把开头写到位,不重复清")
    func finishesInterruptedRebuild() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙")
        let update = try #require(try session.surface().systemNodes.last)
        try session.append(.systemMessage(SystemMessageData(turn: 2, step: 0, message: SystemMessage(
            id: "cleared", content: [], source: SystemPromptMessageSource(sections: [])))),
        surfaceOp: .replace(startSeq: update.seq, endSeq: update.seq), sourceEventSeqs: [update.seq])
        let before = systemEvents(session)
        try await turn(session, model, "乙", tools: ["look", "click"])
        let last = try #require(model.requests.last)
        #expect(last.system == "你是助手。乙")
        #expect(reminders(last).isEmpty)
        #expect(systemEvents(session) == before + 1)
    }

    @Test("留着更新时走收尾一问(不带工具):开头不动,更新还在")
    func wrapUpKeepsHead() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙")
        try await turn(session, model, "乙", events: wrappingUp())
        let last = try #require(model.requests.last)
        #expect(last.tools.isEmpty)
        #expect(last.system == "你是助手。甲")
        #expect(reminders(last).count == 1)
    }

    @Test("收尾之后的下一轮目录又变:仍是追加,开头不动")
    func appendsAfterWrapUp() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲", events: wrappingUp())
        try await turn(session, model, "乙")
        let last = try #require(model.requests.last)
        #expect(last.system == "你是助手。甲")
        #expect(reminders(last).count == 1)
    }

    @Test("收尾前刚压缩过:收尾那一问照样并回,更新不丢")
    func wrapUpAfterCompactionRebuilds() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        // 这一轮开头追加「乙」,第一步不压;收尾那一步的步边界上把它盖掉
        try await turn(session, model, "乙", compactor: CoverUpdate(at: .stepBoundary, skipping: 1), events: wrappingUp())
        let last = try #require(model.requests.last)
        #expect(last.tools.isEmpty)
        #expect(last.system == "你是助手。乙")
        #expect(reminders(last).isEmpty)
    }

    /// 测试用的密钥抹除:落盘时认出来的换掉
    private static let redact: @Sendable (String) -> String = {
        $0.replacingOccurrences(of: "sk-[A-Za-z0-9]+", with: "〔密钥〕", options: .regularExpression)
    }

    /// 落盘再读回:系统消息等自由文本过一遍抹除器(用落盘那个函数本身)
    private func reloaded(_ session: SessionLog) throws -> SessionLog {
        try SessionLog(id: session.id, seed: session.snapshotEvents().map { $0.redactingFreeText(Self.redact) },
                       header: session.header)
    }

    @Test("段里有密钥样的文字:每次重启后至多重写一次开头,不追加提醒,发出去的是原文")
    func redactedHeadIsRewrittenNotAppended() async throws {
        var session = try makeSession()
        let model = model()
        let catalog = "令牌 sk-abc123"
        try await turn(session, model, catalog, persisted: Self.redact)
        for _ in 0..<3 {
            session = try reloaded(session)
            let before = systemEvents(session)
            try await turn(session, model, catalog, persisted: Self.redact)
            try await turn(session, model, catalog, persisted: Self.redact)
            #expect(systemEvents(session) == before + 1)
        }
        #expect(model.requests.allSatisfy { $0.system == "你是助手。" + catalog })
        #expect(model.requests.allSatisfy { reminders($0).isEmpty })
    }

    @Test("没有密钥样的文字:重启后什么都不多记;一字没变时抹除器不跑")
    func plainHeadUntouchedByRedactor() async throws {
        let calls = Box<Int>()
        let counting: @Sendable (String) -> String = { calls.value = (calls.value ?? 0) + 1; return Self.redact($0) }
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲", persisted: counting)
        let again = try reloaded(session)
        try await turn(again, model, "甲", persisted: counting)
        #expect(systemEvents(again) == 1)
        #expect(calls.value == nil)
        try await turn(again, model, "乙", persisted: counting)
        #expect(reminders(try #require(model.requests.last)).count == 1)
    }

    @Test("目录变了两次:开头逐字不动,前一次请求的条目是后一次的开头,更新依次追加;一字没变不多记")
    func changesAppend() async throws {
        let session = try makeSession()
        let model = model()
        for catalog in ["甲", "乙", "丙", "丙"] { try await turn(session, model, catalog) }
        let requests = model.requests
        #expect(requests.map(\.system) == Array(repeating: "你是助手。甲", count: 4))
        for index in 1..<requests.count {
            #expect(Array(requests[index].items.prefix(requests[index - 1].items.count)) == requests[index - 1].items)
        }
        #expect(requests.map { reminders($0).count } == [0, 1, 2, 2])
        #expect(reminders(requests[2]).last?.contains("丙") == true)
        #expect(systemEvents(session) == 3)
        #expect(try restoredRequests(session) == requests)
    }

    @Test("工具清单同时变了:前缀已断,并回开头,历史里没有旧提醒")
    func toolChangeRebuilds() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙")
        try await turn(session, model, "丙", tools: ["look", "click"])
        let last = try #require(model.requests.last)
        #expect(last.system == "你是助手。丙")
        #expect(reminders(last).isEmpty)
        #expect(try restoredRequests(session) == model.requests)
    }

    @Test("压缩成功之后,下一次请求并回开头")
    func compactionRebuilds() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙")
        try compactFirstExchange(session)
        try await turn(session, model, "乙")
        let last = try #require(model.requests.last)
        #expect(last.system == "你是助手。乙")
        #expect(reminders(last).isEmpty)
        #expect(try restoredRequests(session) == model.requests)
    }

    @Test("重启后接着聊(只凭日志重新建一场):结果相同")
    func survivesReload() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙")
        let reloaded = try SessionLog(id: session.id, seed: session.snapshotEvents(), header: session.header)
        try await turn(reloaded, model, "乙")
        let requests = model.requests
        #expect(requests[2].system == "你是助手。甲")
        #expect(reminders(requests[2]) == reminders(requests[1]))
        #expect(systemEvents(reloaded) == 2)
    }

    @Test("追加过更新之后,估算锚点仍按开头那条算得出系数")
    func calibrationAfterAppend() async throws {
        let session = try makeSession()
        let model = model()
        try await turn(session, model, "甲")
        try await turn(session, model, "乙")
        let specs = ScriptedTools(specs: ["look"]).specs
        let envelope = RequestEnvelope(system: "你是助手。甲", tools: specs, observes: false)
        #expect(try TokenEstimator().calibrationScale(session, envelope: envelope) != nil)
    }
}
