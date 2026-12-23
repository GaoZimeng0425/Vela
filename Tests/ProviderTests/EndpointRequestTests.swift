import Foundation
import Testing
import AgentCore
@testable import Provider

@Suite("智谱专有参数只发给智谱")
struct EndpointParameterTests {
    private func body(url: String) throws -> [String: Any] {
        var config = OpenAICompatibleClient.Config(apiKey: "k", baseURL: try ModelEndpoint.parse(url).get().requestURL)
        config.reasoningEffort = "low"
        config.clearThinking = true
        config.carryReasoning = true
        let request = ModelRequest(system: "s", items: [.user("hi")],
                                   tools: [ToolSpec(name: "t", description: "d", parameters: [])])
        let data = try #require(try OpenAICompatibleClient(config: config).buildRequest(request).httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("智谱:tool_stream、thinking、reasoning_effort 照旧")
    func glm() throws {
        let body = try body(url: "https://open.bigmodel.cn/api/paas/v4")
        #expect(body["tool_stream"] as? Bool == true)
        #expect(body["reasoning_effort"] as? String == "low")
        #expect((body["thinking"] as? [String: Any])?["clear_thinking"] as? Bool == false)
    }

    @Test("别家:三个字段都不带,其余照旧")
    func other() throws {
        let body = try body(url: "https://api.example.com/v1")
        #expect(body["tool_stream"] == nil)
        #expect(body["reasoning_effort"] == nil)
        #expect(body["thinking"] == nil)
        #expect(body["tools"] != nil)
        #expect(body["stream"] as? Bool == true)
        #expect(body["max_tokens"] != nil)
    }
}

@Suite("带图请求的去处")
struct ImageRoutingModelTests {
    private final class Recorder: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ModelRequest] = []
        var requests: [ModelRequest] { lock.withLock { seen } }

        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            lock.withLock { seen.append(request) }
            return AsyncThrowingStream { $0.finish() }
        }
    }

    private let withImage = ModelRequest(system: "s", items: [
        .user("看看这个"),
        .observation(Observation(text: "【屏幕观察】", imageJPEG: Data([1]), capturedAt: 7)),
    ], runtimeContext: "ctx")

    @Test("带图且有能看图的模型:发给它,请求原样")
    func routesImages() {
        let text = Recorder(), image = Recorder()
        _ = ImageRoutingModel(text: text, image: image).stream(withImage)
        #expect(image.requests == [withImage])
        #expect(text.requests.isEmpty)
    }

    @Test("无图:走决策模型")
    func routesText() {
        let text = Recorder(), image = Recorder()
        let plain = ModelRequest(system: "s", items: [.observation(Observation(text: "屏幕"))])
        _ = ImageRoutingModel(text: text, image: image).stream(plain)
        #expect(text.requests == [plain])
        #expect(image.requests.isEmpty)
    }

    @Test("没有能看图的模型:去掉图片,观察文字末尾注明原因,其余不动")
    func stripsImages() throws {
        let text = Recorder()
        _ = ImageRoutingModel(text: text, image: nil).stream(withImage)
        let sent = try #require(text.requests.first)
        #expect(sent.items.count == 2)
        #expect(sent.items[0] == .user("看看这个"))
        #expect(sent.runtimeContext == "ctx")
        guard case .observation(let observation) = sent.items[1] else {
            Issue.record("第二条应当还是观察")
            return
        }
        #expect(observation.imageJPEG == nil)
        #expect(observation.capturedAt == 7)
        #expect(observation.text == "【屏幕观察】\n" + ImageRoutingModel.droppedImageNote)
        #expect(ImageRoutingModel.droppedImageNote.contains("没有配能看图的模型"))
    }
}
