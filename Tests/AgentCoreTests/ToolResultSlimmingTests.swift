import Foundation
import Testing
@testable import AgentCore

/// 工具结果瘦身(ADR-0024 4.8 第 4 条;第 6 节第 2 步验收:一条超长工具结果瘦身后,
/// 记账数字随之下降,原条目仍在账上)。
@Suite("工具结果瘦身", .timeLimit(.minutes(1)))
struct ToolResultSlimmingTests {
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

    @Test("验收:超长工具结果瘦身后记账数字下降,原条目仍在账上、仍在原样投影里")
    func acceptance() async {
        let ledger = Conversation(items: [.user("查日志"), call("c1"), result("c1", long(5_000)), .assistant(AssistantMessage(text: "看完了"))])
        let slimmer = slimming(window: 4_000)  // 触发线 3200:瘦前约 7000(含新观察余量 2000),瘦后约 2100
        let report = slimmer.check(ledger, envelope: envelope)
        #expect(report.triggered)
        #expect(report.slimmedSeqs == [3])
        #expect(report.tokensAfter < report.tokensBefore)
        #expect(report.tokensAfter == TokenEstimator().nextRequestTokens(report.ledger, envelope: envelope))
        #expect(!report.stillOverTrigger)
        #expect(report.failure == nil)
        #expect(report.reason == .stepBoundary)
        // 原条目仍在账上;原样投影不变(短版不进原样投影)
        #expect(report.ledger.entries.prefix(4) == ledger.entries[...])
        #expect(report.ledger.items == ledger.items)
        // 只追加一条替换,只盖 #3,锚点 = #3
        #expect(report.ledger.entries.last?.kind
                == .item(result("c1", Self.expectedShort(long(5_000), seq: 3)), .replace(firstSeq: 3, lastSeq: 3, anchorSeq: 3)))
        // 模型视图里短版顶替原位,调用与结果仍成对
        let view = report.ledger.compactedForModel()
        #expect(view.count == 4)
        #expect(detail(view[2]) == Self.expectedShort(long(5_000), seq: 3))
        // compact 口交回同一本账
        #expect(await slimmer.compact(ledger, envelope: envelope) == report.ledger)
    }

    static func expectedShort(_ text: String, seq: Int) -> String {
        String(repeating: "H", count: 20) + "\n\n〔中间省略 \(text.unicodeScalars.count - 30) 字,完整内容见 #\(seq)〕\n\n"
            + String(repeating: "T", count: 10)
    }

    @Test("没到触发线:原样交回,什么也不追加")
    func belowTrigger() {
        let ledger = Conversation(items: [call("c1"), result("c1", long(500))])
        let report = slimming(window: 1_000_000).check(ledger, envelope: envelope)
        #expect(!report.triggered)
        #expect(report.ledger == ledger)
        #expect(report.slimmedSeqs.isEmpty)
        #expect(report.tokensAfter == report.tokensBefore)
    }

    @Test("到了触发线也只瘦超阈值的工具结果;用户的话、模型回复、观察不动")
    func onlyOversizedToolResults() {
        let ledger = Conversation(items: [
            .user(long(5_000)), call("c1"), result("c1", long(100)), call("c2"), result("c2", long(101)),
            .observation(Observation(text: long(5_000))),
        ])
        let report = slimming(window: 10).check(ledger, envelope: envelope)
        #expect(report.slimmedSeqs == [5])
        #expect(report.stillOverTrigger)  // 还超:交给摘要(第 3 步)
    }

    @Test("视图里超阈值的一次全瘦,按视图顺序入账;效果分档与成败保留")
    func slimsAllInViewOrder() throws {
        let ledger = Conversation(items: [
            call("c1"), result("c1", long(300), effect: .uncertain), call("c2"), result("c2", long(400)),
        ])
        let report = slimming(window: 10).check(ledger, envelope: envelope)
        #expect(report.slimmedSeqs == [2, 4])
        let added = report.ledger.entries.suffix(2).map(\.kind)
        guard case .item(.toolResult(_, _, let first), .replace(2, 2, 2, nil)) = added[0],
              case .item(.toolResult(_, _, let second), .replace(4, 4, 4, nil)) = added[1] else {
            Issue.record("应按视图顺序各追加一条只盖一条的替换:\(added)")
            return
        }
        #expect(first.effect == .uncertain && first.ok)
        #expect(first.image == nil)
        #expect(second.detail == Self.expectedShort(long(400), seq: 4))
    }

    @Test("瘦过的不再瘦:第二次检查不叠短版")
    func idempotent() {
        let ledger = Conversation(items: [call("c1"), result("c1", long(5_000))])
        let slimmer = slimming(window: 10)
        let once = slimmer.check(ledger, envelope: envelope).ledger
        let twice = slimmer.check(once, envelope: envelope)
        #expect(twice.triggered)
        #expect(twice.slimmedSeqs.isEmpty)
        #expect(twice.ledger == once)
    }

    @Test("被别的替换盖住的原条目不再瘦(只看模型视图)")
    func coveredNotSlimmed() throws {
        var ledger = Conversation(items: [call("c1"), result("c1", long(5_000)), .user("尾")])
        try ledger.appendReplacement(.user("检查点"), covering: [1, 2])
        let report = slimming(window: 1).check(ledger, envelope: envelope)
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

    @Test("批量追加:重复或不在视图里的序号整批拒绝,账不变")
    func batchValidation() throws {
        var ledger = Conversation(items: [.user("a"), .user("b")])
        try ledger.appendReplacement(.user("盖"), covering: [1])
        let before = ledger
        #expect(throws: LedgerReplacementError.seqNotInView(1)) {
            try ledger.appendSingleReplacements([(2, .user("x")), (1, .user("y"))])
        }
        #expect(throws: LedgerReplacementError.duplicateSeq(2)) {
            try ledger.appendSingleReplacements([(2, .user("x")), (2, .user("y"))])
        }
        #expect(ledger == before)
        // 盖替换条目时锚点继承它的锚点
        try ledger.appendSingleReplacements([(3, .user("再盖"))])
        #expect(ledger.entries.last?.kind == .item(.user("再盖"), .replace(firstSeq: 3, lastSeq: 3, anchorSeq: 1)))
        #expect(ledger.compactedForModel() == [.user("再盖"), .user("b")])
    }

    @Test("接口报超长时不看触发线,超阈值的照样瘦")
    func overflowIgnoresTrigger() {
        let ledger = Conversation(items: [call("c1"), result("c1", long(500))])
        let slimmer = slimming(window: 1_000_000)
        #expect(!slimmer.check(ledger, envelope: envelope).triggered)
        let forced = slimmer.check(ledger, envelope: envelope, reason: .contextOverflow)
        #expect(forced.triggered)
        #expect(forced.reason == .contextOverflow)
        #expect(forced.slimmedSeqs == [2])
        #expect(!forced.stillOverTrigger)
    }

    @Test("账按序号原样重建后接着记:短版仍指向原序号,原文不回到模型视图,不再重瘦")
    func shortVersionSurvivesRebuild() throws {
        let big = long(5_000)
        let ledger = Conversation(items: [
            .user("u"), call("c0"), result("c0", "小"), call("c1"), result("c1", big), .assistant(AssistantMessage(text: "好")),
        ])
        let slimmer = slimming(window: 4_000)
        let first = slimmer.check(ledger, envelope: envelope)
        #expect(first.slimmedSeqs == [5])
        let rebuilt = try Conversation(entries: first.ledger.entries).appending(.user("接着说"))
        #expect(detail(rebuilt.compactedForModel()[4]) == Self.expectedShort(big, seq: 5))
        #expect(slimmer.check(rebuilt, envelope: envelope).slimmedSeqs.isEmpty)
    }

    // MARK: - 估算锚定(ADR-0026 第 3 节、第 10 节第 1 步)

    /// acceptance 同一本账,尾上再接一条带请求戳与用量的回复当锚点(配置与 `envelope` 同头:system "sys"、无工具)
    private func anchored(usageInput: Int) throws -> Conversation {
        var ledger = Conversation(items: [.user("查日志"), call("c1"), result("c1", long(5_000)), .assistant(AssistantMessage(text: "看完了"))])
        let requestSeq = ledger.appendUnchecked(.request(RequestConfig(system: "sys", tools: [], model: nil)))
        ledger.appendUnchecked(.item(.assistant(AssistantMessage(text: "看完了")), .append),
                               requestStamp: RequestStamp(requestSeq: requestSeq, sentSeqs: [1, 2, 3, 4], runtimeContext: nil),
                               usage: TokenUsage(input: usageInput, output: 100))
        return ledger
    }

    /// 锚点那次请求的估算量:头部(system "sys" + 无工具 + 无尾部)+ 发出的四条
    private func anchorEstimate() -> Int {
        let estimator = TokenEstimator()
        let base = Conversation(items: [.user("查日志"), call("c1"), result("c1", long(5_000)), .assistant(AssistantMessage(text: "看完了"))])
        return estimator.tokens(of: RequestEnvelope(system: "sys", tools: []))
            + base.items.reduce(0) { $0 + estimator.tokens(of: $1) }
    }

    @Test("验收:同一本账不再过早触发压缩(ADR-0026 第 10 节第 1 步);真实用量与估算同水平时照旧触发")
    func calibrationAvoidsEarlyCompaction() throws {
        let estimator = TokenEstimator()
        let slimmer = slimming(window: 5_000)  // 触发线 4000
        let estimate = anchorEstimate()
        // 锚点记的真实输入约为估算量的一半:校准后到不了触发线,账原样交回。
        // 改前只按字符估算:纯估算约 7000(含 2000 的新观察截图余量)过了线,这条会触发瘦身
        let source = try anchored(usageInput: estimate / 2)
        let calibrated = slimmer.check(source, envelope: envelope)
        #expect(estimator.nextRequestTokens(source, envelope: envelope) > slimmer.budget.triggerTokens)  // 纯估算确实过了线
        #expect(!calibrated.triggered)
        #expect(calibrated.ledger == source)
        #expect(calibrated.slimmedSeqs.isEmpty)
        #expect(calibrated.tokensAfter == calibrated.tokensBefore)
        // 真实用量与估算同水平(系数 1)时照旧触发,瘦的还是那条超长的工具结果
        let honest = slimmer.check(try anchored(usageInput: estimate), envelope: envelope)
        #expect(honest.triggered)
        #expect(honest.slimmedSeqs == [3])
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

    @Test("接进循环:下一步请求里是短版,短版报 compactionAppended 不报 appended,原样投影留原文")
    func wiredIntoLoop() async throws {
        let model = ScriptedModel([
            AssistantMessage(text: "", calls: [ToolCall(id: "c1", name: "shell", args: [:])]),
            AssistantMessage(text: "完成"),
        ])
        let big = long(5_000)
        let events = LoopEvents()
        let log = Broadcast.recording(on: events)
        let loop = AgentLoop(model: model, tools: BigTools(output: big), sensors: Quiet(), system: "sys",
                             compactor: slimming(window: 4_000), events: events)
        let outcome = try await loop.run(Conversation(items: [.user("看日志")]))
        #expect(model.requests.count == 2)
        #expect(detail(model.requests[0].last) == nil)  // 第一步还没有工具结果
        let secondResult = model.requests[1].first { if case .toolResult = $0 { return true }; return false }
        #expect(detail(secondResult) == Self.expectedShort(big, seq: 5))  // #1 用户 #2 观察 #3 请求配置 #4 回复 #5 结果
        let appended = log.all.compactMap { if case .appended(let entry) = $0 { return entry.item } else { return nil } }
        #expect(appended.contains(result("c1", big)))
        #expect(!appended.contains { detail($0)?.contains("完整内容见") == true })
        let replaced = log.all.compactMap { if case .compactionAppended(let entry) = $0 { return entry } else { return nil } }
        #expect(replaced.count == 1)
        #expect(outcome.conversation.items.contains(result("c1", big)))
    }
}
