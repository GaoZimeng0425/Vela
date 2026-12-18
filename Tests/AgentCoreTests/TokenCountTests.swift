import Foundation
import Testing
@testable import AgentCore

/// 给人看的 token 数只有一种写法(ADR-0026 第 3 节):标题栏、任务卡都从这里取
@Suite("token 数的写法", .timeLimit(.minutes(1)))
struct TokenCountTests {
    @Test("不满一千原样写;一千以上记 K、一百万以上记 M,最多一位小数", arguments: [
        (0, "0"), (999, "999"), (1_000, "1K"), (2_800, "2.8K"), (24_000, "24K"), (128_000, "128K"),
        (999_999, "1M"), (1_000_000, "1M"), (1_500_000, "1.5M"),
    ])
    func short(tokens: Int, expected: String) {
        #expect(TokenCount.short(tokens) == expected)
    }
}
