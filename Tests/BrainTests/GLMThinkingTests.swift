import Foundation
import Testing
@testable import Brain
import ScreenContext

/// GLM 原生 tool-use:请求构造(tools 数组/多轮时序)、响应解析(tool_calls/收口)、
/// 传输层注入固定应答,不打真网。
@Suite("GLMThinking")
struct GLMThinkingTests {
    // MARK: - 响应体解析

    private func responseBody(content: String?, toolCalls: [[String: Any]]? = nil) -> Data {
        var message: [String: Any] = ["role": "assistant"]
        if let content { message["content"] = content } else { message["content"] = "" }
        if let toolCalls { message["tool_calls"] = toolCalls }
        let obj: [String: Any] = [
            "choices": [["message": message, "finish_reason": toolCalls == nil ? "stop" : "tool_calls"]],
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func toolCall(id: String = "call_1", name: String, arguments: String) -> [String: Any] {
        ["id": id, "type": "function", "function": ["name": name, "arguments": arguments]]
    }

    private let specs: [ToolSpec] = [
        ToolSpec(name: "open_app", description: "打开应用", parameters: [
            ToolSpec.Parameter(type: "string", name: "name", description: "应用名", required: true),
        ]),
        ToolSpec(name: "click", description: "点击坐标", parameters: [
            ToolSpec.Parameter(type: "number", name: "x", description: "x", required: true),
            ToolSpec.Parameter(type: "number", name: "y", description: "y", required: true),
            ToolSpec.Parameter(type: "string", name: "button", description: "left/right", required: false),
        ]),
    ]

    @Test("tool_calls 解析:动作 + callID + 参数解码")
    func parseToolCalls() throws {
        let data = responseBody(
            content: nil,
            toolCalls: [toolCall(name: "open_app", arguments: #"{"name":"微信"}"#)])
        let decision = try #require(try GLMThinking.parse(data))
        #expect(decision.tool == "open_app")
        #expect(decision.args == ["name": "微信"])
        #expect(decision.callID == "call_1")
        #expect(decision.say == "执行 open_app")  // content 空 → 合成标签
    }

    @Test("收口:无 tool_calls 时 content 即总结")
    func parseFinalTalk() throws {
        let data = responseBody(content: "都办好了,备忘录里已写入")
        let decision = try #require(try GLMThinking.parse(data))
        #expect(decision.tool == nil)
        #expect(decision.say.contains("都办好了"))
    }

    @Test("空 content 且无 tool_calls = nil(调用方报错)")
    func parseEmptyIsNil() {
        #expect((try? GLMThinking.parse(responseBody(content: nil))) == nil)
    }

    // MARK: - 请求构造

    @Test("tools 数组:schema 完整(required 集合/类型)")
    func toolsArrayShape() throws {
        let array = GLMThinking.toolsArray(specs)
        #expect(array.count == 2)
        let open = array[0]["function"] as! [String: Any]
        #expect(open["name"] as? String == "open_app")
        let params = open["parameters"] as! [String: Any]
        #expect((params["required"] as? [String]) == ["name"])
        let click = (array[1]["function"] as! [String: Any])["parameters"] as! [String: Any]
        #expect((click["required"] as? [String]) == ["x", "y"])  // button 非必填
    }

    @Test("首轮:system+user(带图);tools 进请求体")
    func firstRoundRequest() throws {
        let thinking = GLMThinking(config: .init(apiKey: "k"), tools: specs)
        let pack = ContextPack(frontmostApp: "Safari", windowTitle: "新闻", screenshotJPEG: Data([1]), capturedAt: 1)
        let req = try thinking.buildRequest(transcript: "打开微信", turns: [], context: pack, model: "glm-5.3-flash")
        let body = try #require(try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])
        #expect(body["tools"] != nil)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        let userContent = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(userContent.first?["type"] as? String == "image_url")
    }

    @Test("多轮:assistant(tool_calls 原样回放)+tool(带 id)+最新图挂末位 user")
    func multiTurnMessages() throws {
        let thinking = GLMThinking(config: .init(apiKey: "k"), tools: specs)
        let turns: [AgentTurn] = [
            .decision(AgentDecision(say: "先打开", tool: "open_app", args: ["name": "备忘录"], callID: "call_9")),
            .toolResult(tool: "open_app", ok: true, detail: "已打开 备忘录", callID: "call_9"),
        ]
        let req = try thinking.buildRequest(transcript: "记一条", turns: turns, context: ContextPack(frontmostApp: "备忘录"), model: "glm-5.3")
        let body = try #require(try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 5)  // system + user(指令) + assistant + tool + user(最新)
        let assistant = messages[2]
        #expect(assistant["role"] as? String == "assistant")
        let calls = try #require(assistant["tool_calls"] as? [[String: Any]])
        #expect(calls[0]["id"] as? String == "call_9")
        let tool = messages[3]
        #expect(tool["role"] as? String == "tool")
        #expect(tool["tool_call_id"] as? String == "call_9")
        #expect((tool["content"] as? String)?.contains("已打开") == true)
        // 最新上下文挂最后一条 user(时序线性)
        #expect(messages[4]["role"] as? String == "user")
        #expect(((messages[4]["content"] as? String) ?? "").contains("继续决定下一个动作"))
    }

    @Test("encodeArgs:字典序稳定")
    func argsEncoding() {
        #expect(GLMThinking.encodeArgs(["b": "2", "a": "1"]) == #"{"a":"1","b":"2"}"#)
        #expect(GLMThinking.encodeArgs([:]) == "{}")
    }

    // MARK: - 决策全链(注入传输)

    @Test("决策链:HTTP 非 200 重试一次后仍败 → 可读错误")
    func decideHTTPErrorAfterRetry() async {
        let counter = Counter()
        let thinking = GLMThinking(config: .init(apiKey: "k"), tools: specs) { _ in
            _ = counter.next()
            throw ThinkingError.http(500, "boom")
        }
        await #expect(throws: ThinkingError.self) {
            _ = try await thinking.decide(transcript: "x", context: ContextPack(frontmostApp: ""))
        }
        #expect(counter.count == 2)
    }

    @Test("决策链:传输失败重试一次后成功")
    func transportRetry() async throws {
        let counter = Counter()
        let thinking = GLMThinking(config: .init(apiKey: "k"), tools: specs) { _ in
            if counter.next() == 1 {
                throw URLError(.notConnectedToInternet)
            }
            let obj: [String: Any] = ["choices": [["message": ["content": "好了", "tool_calls": []]]]]
            return (try! JSONSerialization.data(withJSONObject: obj), Self.httpOK)
        }
        let decision = try await thinking.decide(transcript: "x", context: ContextPack(frontmostApp: "a"))
        #expect(decision.say == "好了")
        #expect(counter.count == 2)
    }

    @Test("决策链:正文非工具非收口 → 显式抛错(不伪装收口)")
    func decideGarbageThrows() async {
        let thinking = GLMThinking(config: .init(apiKey: "k"), tools: specs) { _ in
            let obj: [String: Any] = ["choices": [["message": ["content": ""]]]]  // 空 content 空 calls
            return (try! JSONSerialization.data(withJSONObject: obj), Self.httpOK)
        }
        do {
            _ = try await thinking.decide(transcript: "x", context: ContextPack(frontmostApp: "a"))
            Issue.record("应当抛 badResponse")
        } catch let error as ThinkingError {
            guard case .badResponse = error else { Issue.record("错误类型不对: \(error)"); return }
        } catch {
            Issue.record("意外错误类型: \(error)")
        }
    }

    private static var httpOK: HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }

    // MARK: - API key 解析

    @Test("key 解析:环境变量优先,zshrc 兜底,均无则 nil")
    func keyResolution() throws {
        #expect(GLMThinking.resolveAPIKey(environment: ["ZAI_API_KEY": "sk-env"], zshrcPath: "/nonexistent") == "sk-env")
        #expect(GLMThinking.resolveAPIKey(environment: [:], zshrcPath: "/nonexistent") == nil)

        let zshrc = FileManager.default.temporaryDirectory.appendingPathComponent("vela-test-\(UUID().uuidString).zshrc")
        try "export ZAI_API_KEY=\"sk-from-zshrc\"\n".write(to: zshrc, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: zshrc) }
        #expect(GLMThinking.resolveAPIKey(environment: [:], zshrcPath: zshrc.path) == "sk-from-zshrc")
    }
}

/// @Sendable 闭包里可变的调用计数(Swift 6 不许闭包捕获 var)。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}
