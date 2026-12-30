import Foundation
import Testing
@testable import AgentCore

/// ADR-0026 批次一加的类型:用量、出错分类、条目与工具上的新字段、结局上的新字段。
/// 只加类型与透传,循环的行为不变——这一组盯的是旧记录读回不报错、没用的字段落盘时不写
@Suite("用量与结局的类型", .timeLimit(.minutes(5)))
struct UsageTypesTests {
    private func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys // 键按字序:方便拿整串字符串对落盘的样子
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test("用量:口径是输入含命中缓存、合计等于输入加输出;没报的可选项落盘时不写;旧记录没有合计就按两项算")
    func usageCodec() throws {
        let full = TokenUsage(input: 120, output: 30, cachedInput: 80, reasoningOutput: 12, total: 150)
        #expect(try roundTrip(full) == full)
        #expect(try json(full) == #"{"cachedInput":80,"input":120,"output":30,"reasoningOutput":12,"total":150}"#)
        let bare = TokenUsage(input: 7, output: 2)
        #expect(bare.total == 9)
        #expect(try json(bare) == #"{"input":7,"output":2,"total":9}"#)
        // 旧写法(没有合计)读回照样有合计
        let old = try JSONDecoder().decode(TokenUsage.self, from: Data(#"{"input":40,"output":5}"#.utf8))
        #expect(old == TokenUsage(input: 40, output: 5, total: 45))
    }

    @Test("用量累加:可选的两项有一边没报,合计里也不算;缓存占比没报缓存时为空")
    func usageSum() {
        let a = TokenUsage(input: 10, output: 4, cachedInput: 6, reasoningOutput: 1)
        let b = TokenUsage(input: 5, output: 1, cachedInput: 5)
        #expect(a.adding(b) == TokenUsage(input: 15, output: 5, cachedInput: 11, total: 20))
        #expect(a.adding(TokenUsage(input: 1, output: 1)) == TokenUsage(input: 11, output: 5, total: 16))
        #expect(TokenUsage.sum([a, b]) == a.adding(b))
        #expect(TokenUsage.sum([]) == nil)
        #expect(a.cachedFraction == 0.6)
        #expect(TokenUsage(input: 3, output: 1).cachedFraction == nil)
    }

    @Test("账条目:用量与「被打断」没用的不写,旧条目读回是空与 false;带了的原样往返")
    func ledgerEntryCodec() throws {
        let plain = LedgerEntry(seq: 3, kind: .item(.assistant(AssistantMessage(text: "好")), .append))
        // 没用的字段不写:整条只有 kind 与 seq 两个键
        let plainObject = try #require(JSONSerialization.jsonObject(with: Data(try json(plain).utf8)) as? [String: Any])
        #expect(Set(plainObject.keys) == ["kind", "seq"])
        let marked = LedgerEntry(seq: 4, kind: .item(.assistant(AssistantMessage(text: "说到")), .append),
                                 requestStamp: RequestStamp(requestSeq: 1, sentSeqs: [1, 2], runtimeContext: nil),
                                 usage: TokenUsage(input: 9, output: 3), interrupted: true)
        #expect(try roundTrip(marked) == marked)
        let text = try json(marked)
        #expect(text.contains(#""usage":{"input":9,"output":3,"total":12}"#))
        #expect(text.contains(#""interrupted":true"#))
        let old = try JSONDecoder().decode(LedgerEntry.self, from: Data(try json(plain).utf8))
        #expect(old.usage == nil && !old.interrupted)
    }

    @Test("工具上的三个声明:默认值落盘时不写,旧请求配置里的工具清单读回按默认;声明了的才写")
    func toolSpecCodec() throws {
        let defaults = ToolSpec(name: "click", description: "点", parameters: [ToolParam(type: "number", name: "x", description: "")])
        // 与加这三个字段之前一个样(对照样本靠它逐字相同)
        #expect(try json(defaults) == #"{"description":"点","name":"click","parameters":[{"description":"","name":"x","required":true,"type":"number"}]}"#)
        let old = try JSONDecoder().decode(ToolSpec.self, from: Data(#"{"name":"look","description":"看","parameters":[]}"#.utf8))
        #expect(old.needsFreshObservation && !old.runsConcurrently && old.toast == nil)
        let declared = ToolSpec(name: "look", description: "看", parameters: [], needsFreshObservation: false, runsConcurrently: true,
                                toast: "记待办:{title}")
        #expect(try roundTrip(declared) == declared)
        #expect(try json(declared).contains(#""needsFreshObservation":false"#))
        #expect(try json(declared).contains(#""runsConcurrently":true"#))
        #expect(try json(declared).contains(#""toast":"记待办:{title}""#))
    }

    @Test("结局:默认没有截断、没有丢调用、没有原地打转的原因;步边界上收的原地打转带着原因")
    func outcomeFields() throws {
        let ledger = Conversation()
        let plain = LoopOutcome(conversation: ledger, finalText: "好", lastToolOK: true, hitStepLimit: false, stuck: false)
        #expect(!plain.truncated && plain.droppedCalls == 0 && plain.stuckReason == nil)
        // 老写法(不传原因)就是「连着被拦」
        let legacy = TurnEnding(stuck: true, reason: "连着 3 步被拦")
        #expect(legacy.cause == .refused)
        let repeated = LoopOutcome(conversation: ledger, finalText: "", lastToolOK: false, hitStepLimit: false, stuck: true,
                                   boundaryEnding: TurnEnding(stuck: true, reason: "同一个调用连着重复", cause: .repeatedCall))
        #expect(repeated.stuckReason == .repeatedCall)
        // 不算原地打转的收口没有原因
        let closed = LoopOutcome(conversation: ledger, finalText: "", lastToolOK: true, hitStepLimit: false, stuck: false,
                                 boundaryEnding: TurnEnding(stuck: false, reason: "见好就收", cause: .repeatedFailure))
        #expect(closed.stuckReason == nil)
        #expect(try roundTrip(StuckReason.repeatedFailure) == .repeatedFailure)
    }

    @Test("结束原因:接口的写法整理成中立形态,认不得的原样留着")
    func finishReasons() {
        #expect(ModelFinishReason(wire: "stop") == .stop)
        #expect(ModelFinishReason(wire: "tool_calls") == .toolCalls)
        #expect(ModelFinishReason(wire: "length") == .length)
        #expect(ModelFinishReason(wire: "network_error") == .networkError)
        #expect(ModelFinishReason(wire: "whatever") == .unknown("whatever"))
    }

    @Test("出错分类:循环自己抛的两个错也带分类——上下文超长、流没结束")
    func loopErrorsCarryFailure() {
        #expect(modelFailure(of: ContextWindowExceeded(detail: "x")) == ModelFailure(kind: .overflow))
        #expect(modelFailure(of: ModelStreamIncomplete()) == ModelFailure(kind: .streamBroke))
        #expect(!ModelFailure(kind: .overflow).isRetryable)
        #expect(ModelFailure(kind: .rateLimited, retryAfter: .seconds(2)).retryAfter == .seconds(2))
    }
}
