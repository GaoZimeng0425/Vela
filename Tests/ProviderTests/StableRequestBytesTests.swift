import AgentCore
import Foundation
import Testing
@testable import Provider

/// 前缀缓存只认逐字相同的开头,工具声明又在提示词最前面:请求体的键序一变,整段对话都要从头算
/// (2026-12-28 查出:没固定键序时 641 次回复的输入几乎全没命中)。
@Suite("请求体的字节稳定", .timeLimit(.minutes(1)))
struct StableRequestBytesTests {
    private static let tools: [ToolSpec] = (0..<12).map { index in
        ToolSpec(name: "tool_\(index)", description: "第 \(index) 个工具", parameters: (0...(index % 4)).map {
            ToolParam(type: "string", name: "param_\($0)", description: "第 \($0) 个参数", required: $0 == 0)
        })
    }

    private static let history: [ConversationItem] = [
        .user("看看下载文件夹"),
        .assistant(AssistantMessage(text: "", calls: [
            ToolCall(id: "call_1", name: "tool_3", arguments: .object(["param_0": .string("a"), "param_1": .string("b"), "param_2": .string("c")])),
        ])),
        .toolResult(callID: "call_1", name: "tool_3", result: ToolResult(ok: true, detail: "三个文件")),
    ]

    private static func bytes(_ items: [ConversationItem]) throws -> Data {
        let client = OpenAICompatibleClient(config: .init(apiKey: "k"))
        return try #require(try client.buildRequest(ModelRequest(system: "sys", items: items, tools: tools)).httpBody)
    }

    @Test("同一份请求拼多少次,写出来都逐字相同")
    func sameRequestSameBytes() throws {
        // 全留着再比:字典的遍历顺序跟着存储地址走,放掉重建会复用地址,看不出乱序
        let bodies = try (0..<50).map { _ in try Self.bytes(Self.history) }
        #expect(Set(bodies).count == 1)
    }

    @Test("多聊一步:上一次请求的历史原样是这一次的开头")
    func nextStepKeepsPrefix() throws {
        let before = String(decoding: try Self.bytes(Self.history), as: UTF8.self)
        let after = String(decoding: try Self.bytes(Self.history + [.assistant(AssistantMessage(text: "有三个文件")), .user("删掉第一个")]),
                           as: UTF8.self)
        let end = try #require(before.range(of: "],\"model\""))
        #expect(after.hasPrefix(before[..<end.lowerBound] + ","))
        let tools = try #require(before.range(of: "\"tools\":"))
        #expect(after.hasSuffix(before[tools.lowerBound...]))
    }
}
