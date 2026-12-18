import Foundation
import Testing
import AgentCore
@testable import Session

/// 思考回传(ADR-0026 第 5 节):会话记录里带思考的回复原样落盘、读回不丢;没开回传的回复与旧记录没有这一键
@Suite("ItemRecord 思考落盘", .timeLimit(.minutes(1)))
struct ItemRecordReasoningTests {
    @Test("带思考的回复条目:落盘带 reasoning 键,编码→解码往返不丢")
    func roundTrip() throws {
        let record = ItemRecord(item: .assistant(AssistantMessage(
            text: "好", calls: [ToolCall(id: "c1", name: "click", args: ["ref": "e1"])], reasoning: "先想一想")))
        let data = try JSONEncoder().encode(record)
        #expect(String(decoding: data, as: UTF8.self).contains(#""reasoning":"先想一想""#))
        #expect(try JSONDecoder().decode(ItemRecord.self, from: data) == record)
    }

    @Test("旧记录(无 reasoning 键)读回思考为 nil,再落盘不写这一键")
    func legacy() throws {
        let legacy = #"{"role":"assistant","text":"好"}"#
        let record = try JSONDecoder().decode(ItemRecord.self, from: Data(legacy.utf8))
        #expect(record.item == .assistant(AssistantMessage(text: "好")))
        let again = try JSONEncoder().encode(record)
        #expect(!String(decoding: again, as: UTF8.self).contains("reasoning"))
    }
}
