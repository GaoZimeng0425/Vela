import Foundation
import Testing
@testable import AgentCore

/// Conversation:只追加的会话日志 + 发给模型前的压缩策略。
@Suite("Conversation")
struct ConversationTests {
    private func obs(_ text: String, image: Bool = false) -> ConversationItem {
        .observation(Observation(text: text, imageJPEG: image ? Data([1]) : nil))
    }

    @Test("appending 返回新值,原值不变")
    func appendingIsPure() {
        let base = Conversation(items: [.user("hi")])
        let next = base.appending(obs("屏幕"))
        #expect(base.items.count == 1)
        #expect(next.items.count == 2)
    }

    @Test("压缩:只保留最近一条观察,更早的观察丢弃(屏幕已变,旧图只会误导+烧 token)")
    func compactKeepsLatestObservation() {
        let call = ToolCall(id: "c1", name: "open_app", args: ["name": "备忘录"])
        let log = Conversation(items: [
            .user("用户说:记一条"),
            obs("第一屏", image: true),
            .assistant(AssistantMessage(text: "", calls: [call])),
            .toolResult(callID: "c1", name: "open_app", result: .success("已打开")),
            obs("第二屏", image: true),
        ])
        let compacted = log.compactedForModel()
        #expect(compacted.count == 4)
        #expect(compacted.first == .user("用户说:记一条"))
        #expect(compacted.last == obs("第二屏", image: true))
        #expect(!compacted.contains(obs("第一屏", image: true)))
    }

    @Test("压缩:keep=2 保留最近两条")
    func compactKeepTwo() {
        let log = Conversation(items: [obs("a"), obs("b"), obs("c")])
        #expect(log.compactedForModel(keepingLatestObservations: 2) == [obs("b"), obs("c")])
    }

    @Test("Codable 往返(会话日志可落盘 JSONL)")
    func codableRoundTrip() throws {
        let log = Conversation(items: [
            .user("u"),
            obs("o", image: true),
            .assistant(AssistantMessage(text: "t", calls: [ToolCall(id: "1", name: "k", arguments: .object(["a": .bool(true)]))])),
            .toolResult(callID: "1", name: "k", result: .failure("x")),
        ])
        let data = try JSONEncoder().encode(log)
        #expect(try JSONDecoder().decode(Conversation.self, from: data) == log)
    }

    // MARK: - 会话延续(ADR-0014)

    @Test("延续截断:未超预算原样返回")
    func truncatedWithinBudget() {
        let log = Conversation(items: [.user("u1"), .assistant(AssistantMessage(text: "a1")), .user("u2")])
        #expect(log.truncatedForContinuation(maxItems: 10) == log)
    }

    @Test("延续截断:超预算从最旧丢,头部留「已省略」占位,总数不超预算")
    func truncatedOverBudget() {
        let items = (1...10).map { ConversationItem.user("u\($0)") }
        let truncated = Conversation(items: items).truncatedForContinuation(maxItems: 4)
        #expect(truncated.items.count == 4)
        #expect(truncated.items.first == .user("〔更早 7 条已省略〕"))
        #expect(truncated.items.last == .user("u10"))
        #expect(!truncated.items.contains(.user("u1")))
    }

    @Test("剥离图片:观察的 imageJPEG 置空,文本保留(落盘不存截图字节)")
    func strippingImages() {
        let log = Conversation(items: [
            .user("u"),
            obs("带图", image: true),
            obs("不带图"),
        ])
        let stripped = log.strippingImages()
        #expect(stripped.items == [.user("u"), obs("带图"), obs("不带图")])
    }
}
