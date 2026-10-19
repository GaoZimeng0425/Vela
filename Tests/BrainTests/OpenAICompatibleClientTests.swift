import Foundation
import Testing
import AgentCore
@testable import Brain

/// OpenAI 兼容客户端:中立会话 → 线上消息(时序/回放/转义)、响应解析、重试与取消,
/// 传输层注入固定应答,不打真网。
@Suite("OpenAICompatibleClient")
struct OpenAICompatibleClientTests {
    // MARK: - 工具

    private func responseBody(content: String?, toolCalls: [[String: Any]]? = nil) -> Data {
        var message: [String: Any] = ["role": "assistant", "content": content ?? ""]
        if let toolCalls { message["tool_calls"] = toolCalls }
        let obj: [String: Any] = [
            "choices": [["message": message, "finish_reason": toolCalls == nil ? "stop" : "tool_calls"]],
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func wireCall(id: String = "call_1", name: String, arguments: String) -> [String: Any] {
        ["id": id, "type": "function", "function": ["name": name, "arguments": arguments]]
    }

    private let specs: [ToolSpec] = [
        ToolSpec(name: "open_app", description: "打开应用", parameters: [
            ToolParam(type: "string", name: "name", description: "应用名"),
        ]),
        ToolSpec(name: "click", description: "点击坐标", parameters: [
            ToolParam(type: "number", name: "x", description: "x"),
            ToolParam(type: "number", name: "y", description: "y"),
            ToolParam(type: "string", name: "button", description: "left/right", required: false),
        ]),
    ]

    private func body(of request: URLRequest) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
    }

    private static var httpOK: HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }

    // MARK: - 响应解析

    @Test("tool_calls 解析:全部调用保留,参数类型保真")
    func parseToolCalls() throws {
        let data = responseBody(content: "好的", toolCalls: [
            wireCall(id: "a", name: "open_app", arguments: #"{"name":"微信"}"#),
            wireCall(id: "b", name: "click", arguments: #"{"x":100,"y":200.5}"#),
        ])
        let message = try #require(OpenAICompatibleClient.parse(data))
        #expect(message.text == "好的")
        #expect(message.calls.map(\.id) == ["a", "b"])
        #expect(message.calls[0].string("name") == "微信")
        #expect(message.calls[1].arguments["x"] == .number(100))
        #expect(message.calls[1].number("y") == 200.5)
    }

    @Test("arguments 非法 JSON:降级为空对象(工具按缺参报错),不丢调用")
    func parseBadArguments() throws {
        let data = responseBody(content: nil, toolCalls: [wireCall(name: "open_app", arguments: "{oops")])
        let message = try #require(OpenAICompatibleClient.parse(data))
        #expect(message.calls.first?.arguments == .object([:]))
    }

    @Test("收口:无 tool_calls 时 content 即总结")
    func parseFinalTalk() throws {
        let message = try #require(OpenAICompatibleClient.parse(responseBody(content: "都办好了")))
        #expect(message.calls.isEmpty)
        #expect(message.text == "都办好了")
    }

    @Test("空 content 且无 tool_calls = nil(调用方报错)")
    func parseEmptyIsNil() {
        #expect(OpenAICompatibleClient.parse(responseBody(content: nil)) == nil)
    }

    // MARK: - 请求构造

    @Test("tools 数组:schema 完整(required 集合/类型)")
    func toolsArrayShape() throws {
        let array = OpenAICompatibleClient.toolsArray(specs)
        #expect(array.count == 2)
        let open = array[0]["function"] as! [String: Any]
        #expect(open["name"] as? String == "open_app")
        #expect(((open["parameters"] as! [String: Any])["required"] as? [String]) == ["name"])
        let click = (array[1]["function"] as! [String: Any])["parameters"] as! [String: Any]
        #expect((click["required"] as? [String]) == ["x", "y"])
    }

    @Test("首轮:system + user(指令) + user(观察,带图) ;tools 进请求体;有图走视觉模型")
    func firstRoundRequest() throws {
        let client = OpenAICompatibleClient(config: .init(apiKey: "k"))
        let request = ModelRequest(system: "sys", items: [
            .user("用户说:打开微信"),
            .observation(Observation(text: "前台:Safari", imageJPEG: Data([1]))),
        ], tools: specs)
        let body = try body(of: try client.buildRequest(request))
        #expect(body["model"] as? String == "glm-5.3-flash")
        #expect(body["tools"] != nil)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "user", "user"])
        let parts = try #require(messages[2]["content"] as? [[String: Any]])
        #expect(parts.first?["type"] as? String == "image_url")
        #expect(parts.last?["text"] as? String == "前台:Safari")
    }

    @Test("无图走文本模型;无工具不带 tools 字段")
    func textOnlyRequest() throws {
        let client = OpenAICompatibleClient(config: .init(apiKey: "k"))
        let body = try body(of: try client.buildRequest(ModelRequest(system: "s", items: [.user("hi")])))
        #expect(body["model"] as? String == "glm-5.3")
        #expect(body["tools"] == nil)
    }

    @Test("多轮回放:assistant(tool_calls 原样,arguments 合法 JSON 含引号换行)+ tool(带 id)")
    func multiTurnReplay() throws {
        let tricky = ToolCall(id: "call_9", name: "type_text", arguments: .object(["text": .string("他说\"你好\"\n换行")]))
        let request = ModelRequest(system: "s", items: [
            .user("记一条"),
            .assistant(AssistantMessage(text: "", calls: [tricky])),
            .toolResult(callID: "call_9", name: "type_text", result: .success("已输入")),
            .observation(Observation(text: "最新屏幕")),
        ])
        let body = try body(of: try OpenAICompatibleClient(config: .init(apiKey: "k")).buildRequest(request))
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "user", "assistant", "tool", "user"])

        let assistant = messages[2]
        #expect(assistant["content"] is NSNull)  // 空文本 → null(部分端点拒收空串)
        let calls = try #require(assistant["tool_calls"] as? [[String: Any]])
        #expect(calls[0]["id"] as? String == "call_9")
        let arguments = try #require((calls[0]["function"] as? [String: Any])?["arguments"] as? String)
        #expect(JSONValue.parse(arguments) == tricky.arguments)  // 旧 encodeArgs 在这里会产出非法 JSON

        #expect(messages[3]["tool_call_id"] as? String == "call_9")
        #expect((messages[3]["content"] as? String)?.contains("已输入") == true)
        #expect(messages[4]["content"] as? String == "最新屏幕")
    }

    // MARK: - 全链(注入传输)

    @Test("stream:非流式传输一次性给出 done")
    func streamYieldsDone() async throws {
        let client = OpenAICompatibleClient(config: .init(apiKey: "k")) { _ in
            (self.responseBody(content: "好了"), Self.httpOK)
        }
        let message = try await client.complete(ModelRequest(system: "s", items: [.user("x")]))
        #expect(message == AssistantMessage(text: "好了"))
    }

    @Test("HTTP 非 200 重试一次后仍败 → 可读错误")
    func httpErrorAfterRetry() async {
        let counter = Counter()
        let client = OpenAICompatibleClient(config: .init(apiKey: "k")) { _ in
            _ = counter.next()
            let bad = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data("boom".utf8), bad)
        }
        await #expect(throws: ModelError.http(500, "boom")) {
            _ = try await client.complete(ModelRequest(system: "s", items: [.user("x")]))
        }
        #expect(counter.count == 2)
    }

    @Test("传输失败重试一次后成功")
    func transportRetry() async throws {
        let counter = Counter()
        let client = OpenAICompatibleClient(config: .init(apiKey: "k")) { _ in
            if counter.next() == 1 { throw URLError(.notConnectedToInternet) }
            return (self.responseBody(content: "好了"), Self.httpOK)
        }
        let message = try await client.complete(ModelRequest(system: "s", items: [.user("x")]))
        #expect(message.text == "好了")
        #expect(counter.count == 2)
    }

    @Test("取消:不重试,直接冒泡 CancellationError")
    func cancellationNotRetried() async {
        let counter = Counter()
        let client = OpenAICompatibleClient(config: .init(apiKey: "k")) { _ in
            _ = counter.next()
            throw CancellationError()
        }
        await #expect(throws: CancellationError.self) {
            _ = try await client.complete(ModelRequest(system: "s", items: [.user("x")]))
        }
        #expect(counter.count == 1)
    }

    @Test("正文非工具非收口 → 显式抛 badResponse(不伪装收口)")
    func garbageThrows() async {
        let client = OpenAICompatibleClient(config: .init(apiKey: "k")) { _ in
            (self.responseBody(content: ""), Self.httpOK)
        }
        do {
            _ = try await client.complete(ModelRequest(system: "s", items: [.user("x")]))
            Issue.record("应当抛 badResponse")
        } catch let error as ModelError {
            guard case .badResponse = error else { Issue.record("错误类型不对: \(error)"); return }
        } catch {
            Issue.record("意外错误类型: \(error)")
        }
    }

    @Test("未配置 key 的占位模型:一用就报可读错误")
    func unconfigured() async {
        await #expect(throws: ModelError.noAPIKey) {
            _ = try await UnconfiguredModel().complete(ModelRequest(system: "s", items: []))
        }
    }

    // MARK: - API key 解析

    @Test("key 解析:环境变量优先,zshrc 兜底,均无则 nil")
    func keyResolution() throws {
        #expect(APIKeys.resolveZAI(environment: ["ZAI_API_KEY": "sk-env"], zshrcPath: "/nonexistent") == "sk-env")
        #expect(APIKeys.resolveZAI(environment: [:], zshrcPath: "/nonexistent") == nil)

        let zshrc = FileManager.default.temporaryDirectory.appendingPathComponent("vela-test-\(UUID().uuidString).zshrc")
        try "export ZAI_API_KEY=\"sk-from-zshrc\"\n".write(to: zshrc, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: zshrc) }
        #expect(APIKeys.resolveZAI(environment: [:], zshrcPath: zshrc.path) == "sk-from-zshrc")
    }
}

/// @Sendable 闭包里可变的调用计数(Swift 6 不许闭包捕获 var)。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}
