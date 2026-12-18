import Foundation
import Testing
import SessionCore
@testable import AgentCore

/// 工具结果瘦身(ADR-0024 4.8 第 4 条;第 6 节第 2 步验收:一条超长工具结果瘦身后,
/// 记账数字随之下降,原结果仍在日志里)。
@Suite("工具结果瘦身", .timeLimit(.minutes(1)))
struct ToolResultSlimmingTests {

    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    private let envelope = RequestEnvelope(system: "sys")
    private let rules = ToolResultSlimming.Rules(thresholdScalars: 100, headScalars: 20, tailScalars: 10)

    private func call(_ id: String) -> ConversationItem {
        .assistant(AssistantMessage(text: "", calls: [ToolCall(id: id, name: "shell", args: [:])]))
    }

    private func result(_ id: String, _ text: String, effect: ActionEffect? = nil) -> ConversationItem {
        .toolResult(callID: id, name: "shell", result: ToolResult(ok: true, detail: text, effect: effect))
    }

    private func detail(_ item: ConversationItem?) -> String? {
        guard case .toolResult(_, _, let result) = item else { return nil }
        return result.detail
    }

    /// 一段长度为 n 的正文:开头 "H"*20、中间 "中"、结尾 "T"*10,便于核对头尾
    private func long(_ n: Int) -> String {
        String(repeating: "H", count: 20) + String(repeating: "中", count: n - 30) + String(repeating: "T", count: 10)
    }

    private func slimming(window: Int) -> ToolResultSlimming {
        ToolResultSlimming(budget: ContextBudget(windowTokens: window), rules: rules)
    }

    private func history(_ session: SessionLog) throws -> SessionHistory {
        try SessionRequestAssembly.history(of: session, images: NoSessionImages())
    }

    /// 日志里某个调用的结果那条事件(第一次入账的)
    private func resultEvent(_ session: SessionLog, _ id: String) throws -> SessionEvent {
        try #require(session.events(of: "tool/result").first { event in
            if case .toolResult(let data) = event.data { return data.message.toolCallId == id }
            return false
        })
    }

    /// 从面上一条节点到另一条节点(含两端)整段换成一句用户的话(压缩检查点的样子)
    private func cover(_ range: ClosedRange<SessionSeq>, in session: SessionLog, with text: String) throws {
        try session.append(.userMessage(UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: text))], source: .user)),
                           surfaceOp: .replace(startSeq: range.lowerBound, endSeq: range.upperBound),
                           sourceEventSeqs: Array(try session.surface().nodes.filter { range.contains($0) }))
    }

    @Test("验收:超长工具结果瘦身后记账数字下降,原结果仍在日志里,模型历史里短版顶替原位")
    func acceptance() async throws {
        let session = try seededSession([.user("查日志"), call("c1"), result("c1", long(5_000)), .assistant(AssistantMessage(text: "看完了"))])
        let full = try resultEvent(session, "c1").seq
        let slimmer = slimming(window: 4_000)  // 触发线 3200:瘦前约 7000(含新观察余量 2000),瘦后约 2100
        let before = session.events.count
        let report = slimmer.check(session, envelope: envelope)
        #expect(report.triggered)
        #expect(report.slimmedSeqs == [full])
        #expect(report.tokensAfter < report.tokensBefore)
        #expect(report.tokensAfter == TokenEstimator().nextRequestTokens(try history(session), envelope: envelope))
        #expect(!report.stillOverTrigger)
        #expect(report.failure == nil)
        #expect(report.reason == .stepBoundary)
        // 原结果仍在日志里;只追加一条替换结果,只盖它自己那一条
        #expect(session.loggedItems.contains(result("c1", long(5_000))))
        #expect(session.events.count == before + 1)
        #expect(session.events.last?.seq.value == before)
        #expect(session.events.last?.surfaceOp == .replace(startSeq: full, endSeq: full))
        #expect(session.events.last?.sourceEventSeqs == [full])
        if case .toolResult(let data)? = session.events.last?.data {
            #expect(SessionRequestAssembly.text(of: data.message.content) == Self.expectedShort(long(5_000), seq: full.value))
        } else {
            Issue.record("短版不是一条工具结果")
        }
        // 给模型的历史里短版顶替原位,调用与结果仍成对
        let view = session.modelItems
        #expect(view.count == 4)
        #expect(detail(view[2]) == Self.expectedShort(long(5_000), seq: full.value))
        // compact 口交回「给模型的历史变了」
        let other = try seededSession([.user("查日志"), call("c1"), result("c1", long(5_000)), .assistant(AssistantMessage(text: "看完了"))])
        #expect(await slimmer.compact(other, turn: 1, envelope: envelope, reason: .stepBoundary))
    }

    static func expectedShort(_ text: String, seq: Int) -> String {
        String(repeating: "H", count: 20) + "\n\n〔中间省略 \(text.unicodeScalars.count - 30) 字,完整内容见 #\(seq)〕\n\n"
            + String(repeating: "T", count: 10)
    }

    @Test("没到触发线:什么也不追加")
    func belowTrigger() throws {
        let session = try seededSession([call("c1"), result("c1", long(500))])
        let before = session.events.count
        let report = slimming(window: 1_000_000).check(session, envelope: envelope)
        #expect(!report.triggered)
        #expect(session.events.count == before)
        #expect(report.slimmedSeqs.isEmpty)
        #expect(report.tokensAfter == report.tokensBefore)
    }

    @Test("到了触发线也只瘦超阈值的工具结果;用户的话、模型回复、观察不动")
    func onlyOversizedToolResults() throws {
        let session = try seededSession([
            .user(long(5_000)), call("c1"), result("c1", long(100)), call("c2"), result("c2", long(101)),
            .observation(Observation(text: long(5_000))),
        ])
        let report = slimming(window: 10).check(session, envelope: envelope)
        #expect(report.slimmedSeqs == [try resultEvent(session, "c2").seq])
        #expect(report.stillOverTrigger)  // 还超:交给摘要(第 3 步)
        #expect(session.events(of: "tool/result").count == 3)  // 两条原结果 + 一条短版
    }

    @Test("历史里超阈值的一次全瘦,按历史顺序入账;效果分档与成败保留")
    func slimsAllInViewOrder() throws {
        let session = try seededSession([
            call("c1"), result("c1", long(300), effect: .uncertain), call("c2"), result("c2", long(400)),
        ])
        let first = try resultEvent(session, "c1").seq
        let second = try resultEvent(session, "c2").seq
        let report = slimming(window: 10).check(session, envelope: envelope)
        #expect(report.slimmedSeqs == [first, second])
        let added = session.events(of: "tool/result").suffix(2)
        #expect(added.map(\.surfaceOp) == [.replace(startSeq: first, endSeq: first), .replace(startSeq: second, endSeq: second)])
        for (index, event) in added.enumerated() {
            let seq = [first, second][index], length = [300, 400][index]
            guard case .toolResult(let data) = event.data else {
                Issue.record("短版不是一条工具结果")
                continue
            }
            #expect(SessionRequestAssembly.text(of: data.message.content) == Self.expectedShort(long(length), seq: seq.value))
            #expect(data.message.isError != true)
        }
        guard case .toolResult(let firstData)? = added.first?.data else { return }
        #expect(firstData.meta?["effect"] == .string("uncertain"))
    }

    @Test("瘦过的不再瘦:第二次检查不叠短版")
    func idempotent() throws {
        let session = try seededSession([call("c1"), result("c1", long(5_000))])
        let slimmer = slimming(window: 10)
        _ = slimmer.check(session, envelope: envelope)
        let afterOnce = session.events.count
        let twice = slimmer.check(session, envelope: envelope)
        #expect(twice.triggered)
        #expect(twice.slimmedSeqs.isEmpty)
        #expect(session.events.count == afterOnce)
    }

    @Test("被别的替换盖住的原结果不再瘦(只看给模型的历史)")
    func coveredNotSlimmed() throws {
        let session = try seededSession([call("c1"), result("c1", long(5_000)), .user("尾")])
        let nodes = try session.surface().nodes
        try cover(nodes[0]...nodes[1], in: session, with: "检查点")
        #expect(session.modelItems.map { if case .user(let text) = $0 { text } else { "" } } == ["检查点", "尾"])
        let report = slimming(window: 1).check(session, envelope: envelope)
        #expect(report.slimmedSeqs.isEmpty)
    }

    @Test("短版按码点切,不切开代理对;头尾比阈值还宽时不瘦(短版不比原文短)")
    func shortVersionEdges() {
        let emoji = String(repeating: "😀", count: 150)
        let short = slimming(window: 1).shortVersion(of: emoji, fullAt: 7)
        #expect(short?.hasPrefix(String(repeating: "😀", count: 20)) == true)
        #expect(short?.hasSuffix(String(repeating: "😀", count: 10)) == true)
        #expect(short?.contains("完整内容见 #7") == true)
        let wide = ToolResultSlimming(budget: ContextBudget(windowTokens: 1),
                                      rules: .init(thresholdScalars: 10, headScalars: 50, tailScalars: 50))
        #expect(wide.shortVersion(of: String(repeating: "a", count: 60), fullAt: 1) == nil)
        #expect(wide.shortVersion(of: String(repeating: "a", count: 10), fullAt: 1) == nil)  // 不超阈值
    }

    @Test("接口报超长时不看触发线,超阈值的照样瘦")
    func overflowIgnoresTrigger() throws {
        let session = try seededSession([call("c1"), result("c1", long(500))])
        let slimmer = slimming(window: 1_000_000)
        #expect(!slimmer.check(session, envelope: envelope).triggered)
        let forced = slimmer.check(session, envelope: envelope, reason: .contextOverflow)
        #expect(forced.triggered)
        #expect(forced.reason == .contextOverflow)
        #expect(forced.slimmedSeqs == [try resultEvent(session, "c1").seq])
        #expect(!forced.stillOverTrigger)
    }

    @Test("日志按序号原样重放后接着记:短版仍指向原序号,原文不回到模型历史,不再重瘦")
    func shortVersionSurvivesRebuild() throws {
        let big = long(5_000)
        let session = try seededSession([
            .user("u"), call("c0"), result("c0", "小"), call("c1"), result("c1", big), .assistant(AssistantMessage(text: "好")),
        ])
        let full = try resultEvent(session, "c1").seq
        let slimmer = slimming(window: 4_000)
        let first = slimmer.check(session, envelope: envelope)
        #expect(first.slimmedSeqs == [full])
        // 重启读回同一条日志:按原序号重建一场会话,接着记
        let rebuilt = try SessionLog(id: "rebuilt", seed: session.snapshotEvents())
        try rebuilt.append(.userMessage(UserMessage(id: "next", content: [.text(TextBlock(text: "接着说"))], source: .user)),
                           surfaceOp: .append)
        #expect(detail(rebuilt.modelItems[4]) == Self.expectedShort(big, seq: full.value))
        #expect(rebuilt.loggedItems.contains(result("c1", big)))
        #expect(slimmer.check(rebuilt, envelope: envelope).slimmedSeqs.isEmpty)
    }

    // MARK: - 估算锚定(ADR-0026 第 3 节、第 10 节第 1 步)

    /// acceptance 同一场会话,尾上再接一条带用量的回复当锚点(请求头与 `envelope` 同头:system "sys"、无工具)
    private func anchored(usageInput: Int) throws -> SessionLog {
        let session = try seededSession([.user("查日志"), call("c1"), result("c1", long(5_000)), .assistant(AssistantMessage(text: "看完了"))])
        try session.append(.systemMessage(SystemMessageData(turn: 1, step: 0, message: SystemMessage(
            id: "sys", content: [.text(TextBlock(text: "sys"))], source: SystemPromptMessageSource()))), surfaceOp: .append)
        try session.append(.requestHeader(RequestHeaderData(
            header: EpochHeader(config: LlmCallConfig(provider: "vela", model: AgentLoop.unspecifiedModel)), reason: .initial)))
        try session.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 2,
            message: SessionCore.AssistantMessage(id: "a2", content: [.text(TextBlock(text: "看完了"))],
                                                  source: ModelMessageSource(provider: "vela", model: AgentLoop.unspecifiedModel)),
            stream: [], usage: SessionCore.TokenUsage(inputTokens: usageInput, outputTokens: 100))), surfaceOp: .append)
        return session
    }

    /// 锚点那次请求的估算量:头部(system "sys" + 无工具 + 无尾部)+ 发出的四条
    private func anchorEstimate() throws -> Int {
        let estimator = TokenEstimator()
        let base = try seededSession([.user("查日志"), call("c1"), result("c1", long(5_000)), .assistant(AssistantMessage(text: "看完了"))])
        return estimator.tokens(of: RequestEnvelope(system: "sys", tools: []))
            + base.modelItems.reduce(0) { $0 + estimator.tokens(of: $1) }
    }

    @Test("验收:同一场会话不再过早触发压缩(ADR-0026 第 10 节第 1 步);真实用量与估算同水平时照旧触发")
    func calibrationAvoidsEarlyCompaction() throws {
        let estimator = TokenEstimator()
        let slimmer = slimming(window: 5_000)  // 触发线 4000
        let estimate = try anchorEstimate()
        // 锚点记的真实输入约为估算量的一半:校准后到不了触发线,什么都不动。
        // 改前只按字符估算:纯估算约 7000(含 2000 的新观察截图余量)过了线,这条会触发瘦身
        let source = try anchored(usageInput: estimate / 2)
        let calibrated = slimmer.check(source, envelope: envelope)
        #expect(estimator.nextRequestTokens(try history(source), envelope: envelope) > slimmer.budget.triggerTokens)  // 纯估算确实过了线
        #expect(!calibrated.triggered)
        #expect(calibrated.slimmedSeqs.isEmpty)
        #expect(calibrated.tokensAfter == calibrated.tokensBefore)
        // 真实用量与估算同水平(系数 1)时照旧触发,瘦的还是那条超长的工具结果
        let honest = slimmer.check(try anchored(usageInput: estimate), envelope: envelope)
        #expect(honest.triggered)
        #expect(honest.slimmedSeqs.count == 1)
    }

    // MARK: - 接进循环

    final class ScriptedModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [AssistantMessage]
        private var seen: [[ConversationItem]] = []
        init(_ replies: [AssistantMessage]) { self.replies = replies }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let reply = lock.withLock { seen.append(request.items); return replies.count > 1 ? replies.removeFirst() : replies[0] }
            return AsyncThrowingStream { $0.yield(.done(reply)); $0.finish() }
        }
        var requests: [[ConversationItem]] { lock.withLock { seen } }
    }

    struct BigTools: ToolExecuting {
        let specs = [ToolSpec(name: "shell", description: "跑命令", parameters: [])]
        let output: String
        func execute(_ call: ToolCall) async throws -> ToolResult { .success(output) }
    }

    struct Quiet: Sensing {
        func observe() async -> Observation { Observation(text: "屏") }
    }

    @Test("接进循环:下一步请求里是短版;日志里留着原文,短版是一条替换结果")
    func wiredIntoLoop() async throws {
        let model = ScriptedModel([
            AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
            AssistantMessage(text: "完成"),
        ])
        let big = long(5_000)
        let events = LoopEvents()
        let loop = AgentLoop(model: model, tools: BigTools(output: big), sensors: Quiet(), system: "sys",
                             compactor: slimming(window: 4_000), events: events)
        let session = try makeSession()
        _ = try await loop.run(session, opening: [OpeningInput(id: nil, text: "看日志")])
        #expect(model.requests.count == 2)
        #expect(detail(model.requests[0].last) == nil)  // 第一步还没有工具结果
        let secondResult = model.requests[1].first { if case .toolResult = $0 { return true }; return false }
        let full = try resultEvent(session, "c1").seq
        #expect(detail(secondResult) == Self.expectedShort(big, seq: full.value))
        #expect(session.loggedItems.contains(result("c1", big)))
        #expect(session.loggedItems.filter { detail($0)?.contains("完整内容见") == true }.count == 1)  // 短版只有一条
        let results = session.events(of: "tool/result")
        #expect(results.count == 2)
        #expect(results.last?.surfaceOp == .replace(startSeq: full, endSeq: full))
    }
}
