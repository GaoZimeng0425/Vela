import Foundation
import SessionCore
import Testing
@testable import AgentCore

// 系统提示词变动在循环里的样子(ADR-0026 第 22 节):开头不动、更新追加在末尾,前缀断了才并回开头;
// 按日志复原的请求与发出的逐字相同。

@Suite("SystemPromptLoop", .timeLimit(.minutes(1)))
struct SystemPromptLoopTests {
    private let usage = TokenUsage(input: 100, output: 5)

    private func parts(_ catalog: String) -> [SystemPromptPart] {
        [SystemPromptPart(name: "正文", text: "你是助手。"), SystemPromptPart(name: "skill 目录", text: catalog)]
    }

    /// 跑一轮(新建循环,与运行器每轮的做法一样:状态只在日志里)
    private func turn(_ session: SessionLog, _ model: ScriptedLoopModel, _ catalog: String, tools: [String] = ["look"]) async throws {
        let loop = AgentLoop(model: model, tools: ScriptedTools(specs: tools), sensors: nil, systemParts: parts(catalog))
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
        let nodes = try session.surface().nodes
        let covered = Array(nodes.dropFirst().prefix(2))
        let id = UUID().uuidString
        let start = try session.append(.compactionStart(CompactionStartData(compactionId: id, turn: nil)))
        let summary = try session.append(.compactionSummary(CompactionSummaryData(
            compactionId: id, summary: [.text(TextBlock(text: "摘要"))],
            shadowedRange: ShadowedRange(start: covered[0], end: covered[1]), shadowedSeqs: covered,
            shadowedTokenCount: 1, provider: "vela", model: "m", rawOutput: [.text(TextBlock(text: "摘要"))], llmStreamCall: true)))
        try session.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: "摘要"))], source: .user)),
                           surfaceOp: .replace(startSeq: covered[0], endSeq: covered[1]),
                           sourceEventSeqs: [start.seq, summary.seq] + covered)
        try session.append(.compactionEnd(CompactionEndData(compactionId: id, turn: nil)))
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
