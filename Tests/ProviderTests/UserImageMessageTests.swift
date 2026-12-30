import AgentCore
import Foundation
import Testing
@testable import Provider

/// 用户附图发成什么样的线上消息
@Suite("用户附图的线上消息", .timeLimit(.minutes(5)))
struct UserImageMessageTests {
    private func body(of request: URLRequest) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
    }

    @Test("用户附多张图:图按次序在前、文字在后;没取到字节的跳过,一张都没有就发纯文本")
    func userImages() throws {
        let items: [ConversationItem] = [
            .userWithImages("看", [UserImage(name: "a", jpeg: Data([1])), UserImage(name: "b", jpeg: nil),
                                  UserImage(name: "c", jpeg: Data([2]))]),
            .userWithImages("没图", [UserImage(name: "d", jpeg: nil)]),
        ]
        let messages = try #require(try body(of: try OpenAICompatibleClient(config: .init(apiKey: "k"))
                .buildRequest(ModelRequest(system: "s", items: items)))["messages"] as? [[String: Any]])
        let parts = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(parts.compactMap { ($0["image_url"] as? [String: String])?["url"] }
            == ["data:image/jpeg;base64,AQ==", "data:image/jpeg;base64,Ag=="])
        #expect(parts.last?["text"] as? String == "看")
        #expect(messages[2]["content"] as? String == "没图")
    }
}
