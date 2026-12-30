import AgentCore
import Foundation
import Testing
@testable import Session

/// 票 A-2:journal 落盘携带 effect(评审 P2-1);旧记录(A-1 之前)无 effect 键可解码。
@Suite("ItemRecord effect 落盘", .timeLimit(.minutes(5)))
struct ItemRecordEffectTests {
    @Test("带 effect 的工具结果条目:编码→解码往返不丢")
    func roundTrip() throws {
        let record = ItemRecord(item: .toolResult(
            callID: "c1", name: "click",
            result: ToolResult(effect: .uncertain, detail: "已触发 e1")))
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(ItemRecord.self, from: data) == record)
    }

    @Test("旧记录(无 effect 键)可解码,effect 为 nil")
    func decodesLegacyWithoutEffect() throws {
        let legacy = #"{"role":"tool-result","callId":"c1","name":"click","ok":true,"detail":"已点击 e1"}"#
        let record = try JSONDecoder().decode(ItemRecord.self, from: Data(legacy.utf8))
        guard case .toolResult(_, _, let result) = record.item else {
            Issue.record("应解出 tool-result")
            return
        }
        #expect(result.ok && result.effect == nil)
    }
}
