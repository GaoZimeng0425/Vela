import Foundation
import Testing
@testable import AgentCore

/// ToolResult 效果字段(票 A-1 统一效果词表):ok 派生 + 旧会话日志解码兼容。
@Suite("ToolResult 效果", .timeLimit(.minutes(1)))
struct ToolResultEffectTests {
    @Test("效果构造:rejected → 失败;confirmed/delivered → 成功;uncertain → 照旧成功(已触发,看下一轮观察,免得模型误重试)")
    func okDerivation() {
        #expect(ToolResult(effect: .confirmed, detail: "x").ok)
        #expect(ToolResult(effect: .delivered, detail: "x").ok)
        #expect(ToolResult(effect: .uncertain, detail: "x").ok)
        #expect(!ToolResult(effect: .rejected, detail: "x").ok)
    }

    @Test("success/failure 不带效果:只读工具与参数校验没有投递语义")
    func legacyConveniencesHaveNoEffect() {
        #expect(ToolResult.success("x").effect == nil)
        #expect(ToolResult.failure("x").effect == nil)
    }

    @Test("ok 与 effect 可以不一致:个别既有路径(如打字通道全败)ok=false 但 effect=uncertain")
    func okAndEffectDecoupled() {
        let result = ToolResult(ok: false, detail: "打字失败", effect: .uncertain)
        #expect(!result.ok)
        #expect(result.effect == .uncertain)
    }

    @Test("Codable 往返:effect 保留")
    func roundTrip() throws {
        let result = ToolResult(effect: .uncertain, detail: "已触发")
        let data = try JSONEncoder().encode(result)
        #expect(try JSONDecoder().decode(ToolResult.self, from: data) == result)
    }

    @Test("旧会话日志(无 effect 键)可解码,effect 为 nil(ADR-0020 落盘记录不失效)")
    func decodesOldJournalEntries() throws {
        let legacy = #"{"ok":true,"detail":"已打开 备忘录"}"#
        let result = try JSONDecoder().decode(ToolResult.self, from: Data(legacy.utf8))
        #expect(result.ok)
        #expect(result.detail == "已打开 备忘录")
        #expect(result.effect == nil)
    }
}
