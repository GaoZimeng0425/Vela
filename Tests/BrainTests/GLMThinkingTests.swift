import Foundation
import Testing
@testable import Brain

/// @Sendable 闭包里可变的调用计数(Swift 6 不许闭包捕获 var)。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

/// GLM 响应解析与请求构造(传输层注入固定应答,不打真网)。
@Suite("GLMThinking")
struct GLMThinkingTests {
    // MARK: - 响应体解析

    private func responseBody(content: String) -> Data {
        let obj: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": content, "reasoning_content": "思考过程…"]]],
            "usage": ["total_tokens": 1],
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    @Test("纯 JSON 决策")
    func parsePlainJSON() throws {
        let data = responseBody(content: #"{"say":"好的","tool":"open_app","args":{"name":"微信"}}"#)
        let decision = try #require(try GLMThinking.parse(data))
        #expect(decision.say == "好的")
        #expect(decision.tool == "open_app")
        #expect(decision.args == ["name": "微信"])
    }

    @Test("带 ```json 围栏与前后闲话")
    func parseFencedJSON() throws {
        let content = """
        好的,我来帮你。
        ```json
        {"say":"正在打开","tool":"open_app","args":{"name":"备忘录"}}
        ```
        完成。
        """
        let decision = try #require(try GLMThinking.parse(responseBody(content: content)))
        #expect(decision.tool == "open_app")
        #expect(decision.args["name"] == "备忘录")
    }

    @Test("tool 为空串归 null(不执行空工具)")
    func parseEmptyToolString() throws {
        let data = responseBody(content: #"{"say":"好的","tool":"","args":{}}"#)
        let decision = try #require(try GLMThinking.parse(data))
        #expect(decision.tool == nil)
    }

    @Test("决策链:正文非 JSON 显式抛错(不伪装收口)")
    func decideGarbageThrows() async {
        let thinking = GLMThinking(config: .init(apiKey: "k"), toolCatalog: "- open_app") { _ in
            let obj: [String: Any] = ["choices": [["message": ["content": "我想想…再说"]]]]
            return (try! JSONSerialization.data(withJSONObject: obj), HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do {
            _ = try await thinking.decide(transcript: "x", context: ContextPack(frontmostApp: "a"))
            Issue.record("应当抛 badResponse")
        } catch let error as ThinkingError {
            guard case .badResponse = error else {
                Issue.record("错误类型不对: \(error)")
                return
            }
        } catch {
            Issue.record("意外错误类型: \(error)")
        }
    }

    @Test("决策链:传输失败重试一次后成功")
    func transportRetry() async throws {
        let counter = Counter()
        let thinking = GLMThinking(config: .init(apiKey: "k"), toolCatalog: "- open_app") { _ in
            if counter.next() == 1 {
                throw URLError(.notConnectedToInternet)
            }
            let obj: [String: Any] = ["choices": [["message": ["content": #"{"say":"好了","tool":null}"#]]]]
            return (try! JSONSerialization.data(withJSONObject: obj), HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let decision = try await thinking.decide(transcript: "x", context: ContextPack(frontmostApp: "a"))
        #expect(decision.say == "好了")
        #expect(counter.count == 2)
    }

    @Test("tool 为 null 的纯对话")
    func parseTalkOnly() throws {
        let data = responseBody(content: #"{"say":"今天天气不错","tool":null,"args":{}}"#)
        let decision = try #require(try GLMThinking.parse(data))
        #expect(decision.tool == nil)
        #expect(decision.say == "今天天气不错")
    }

    @Test("JSON 内含嵌套大括号与转义引号")
    func parseNestedAndEscapes() throws {
        let content = #"{"say":"查到 {\"a\": {\"b\": 1}} 的结构","tool":null}"#
        let decision = try #require(try GLMThinking.parse(responseBody(content: content)))
        // JSON 解码后转义已还原:嵌套对象原样保留在文案里
        #expect(decision.say == #"查到 {"a": {"b": 1}} 的结构"#)
        #expect(decision.tool == nil)
    }

    @Test("抽不出 JSON 返回 nil(调用方降级)")
    func parseGarbageReturnsNil() {
        #expect((try? GLMThinking.parse(responseBody(content: "抱歉我不知道"))) == nil)
        #expect((try? GLMThinking.parse(Data("not json".utf8))) == nil)
    }

    // MARK: - JSON 抽取器

    @Test("extractJSONObject 从闲话里抠平衡对象")
    func extract() {
        #expect(GLMThinking.extractJSONObject(from: #"前缀 {"a":{"b":2},"c":3} 后缀"#) == #"{"a":{"b":2},"c":3}"#)
        #expect(GLMThinking.extractJSONObject(from: "没有对象") == nil)
        #expect(GLMThinking.extractJSONObject(from: #"{"s":"包含\"转义和}花括号"}"#) == #"{"s":"包含\"转义和}花括号"}"#)
    }

    // MARK: - 请求构造

    @Test("带截图走视觉模型,消息含 image_url;无截图走文本模型")
    func requestBuilding() throws {
        let thinking = GLMThinking(
            config: .init(apiKey: "sk-test"),
            toolCatalog: "- open_app"
        )
        let withShot = ContextPack(frontmostApp: "Safari", windowTitle: "新闻", screenshotJPEG: Data([1, 2, 3]), capturedAt: 1)
        let reqVision = try thinking.buildRequest(transcript: "打开微信", context: withShot, model: "glm-5.3-flash")
        let bodyVision = try #require(try JSONSerialization.jsonObject(with: reqVision.httpBody ?? Data()) as? [String: Any])
        let messages = try #require(bodyVision["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        let userContent = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(userContent.first?["type"] as? String == "image_url")
        #expect(reqVision.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")

        let noShot = ContextPack(frontmostApp: "Safari", windowTitle: "", screenshotJPEG: nil, capturedAt: 1)
        let reqText = try thinking.buildRequest(transcript: "打开微信", context: noShot, model: "glm-5.3")
        let bodyText = try #require(try JSONSerialization.jsonObject(with: reqText.httpBody ?? Data()) as? [String: Any])
        let messagesText = try #require(bodyText["messages"] as? [[String: Any]])
        #expect(messagesText[1]["content"] is String)
    }

    // MARK: - 决策全链(注入传输)

    @Test("决策链:视觉解析失败降级文本模型")
    func decideFallsBackToText() async throws {
        let calls = Counter()
        let thinking = GLMThinking(config: .init(apiKey: "k"), toolCatalog: "- open_app") { _ in
            let n = calls.next()
            let content = n == 1 ? "我想想…" : #"{"say":"打开了","tool":"open_app","args":{"name":"微信"}}"#
            let obj: [String: Any] = ["choices": [["message": ["content": content]]]]
            return (try! JSONSerialization.data(withJSONObject: obj), HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let pack = ContextPack(frontmostApp: "访达", windowTitle: "", screenshotJPEG: Data([1]), capturedAt: 0)
        let decision = try await thinking.decide(transcript: "打开微信", context: pack)
        #expect(calls.count == 2)
        #expect(decision.tool == "open_app")
    }

    @Test("决策链:HTTP 非 200 抛可读错误")
    func decideHTTPError() async {
        let thinking = GLMThinking(config: .init(apiKey: "k"), toolCatalog: "- open_app") { _ in
            (Data("{}".utf8), HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: ThinkingError.self) {
            _ = try await thinking.decide(transcript: "x", context: ContextPack(frontmostApp: "", windowTitle: ""))
        }
    }

    @Test("多轮:历史决策与工具结果按 role 交替进消息")
    func multiTurnMessages() throws {
        let thinking = GLMThinking(config: .init(apiKey: "k"), toolCatalog: "- open_app")
        let turns: [AgentTurn] = [
            .decision(AgentDecision(say: "好", tool: "open_app", args: ["name": "备忘录"])),
            .toolResult(tool: "open_app", ok: true, detail: "已打开 备忘录"),
        ]
        let req = try thinking.buildRequest(transcript: "记一条", turns: turns, context: ContextPack(frontmostApp: "备忘录"), model: "glm-5.3")
        let body = try #require(try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 4)  // system + user + assistant + user(工具结果)
        #expect(messages[2]["role"] as? String == "assistant")
        #expect((messages[2]["content"] as? String)?.contains("open_app") == true)
        let feedback = try #require(messages[3]["content"] as? String)
        #expect(feedback.contains("open_app 执行成功"))
        #expect(feedback.contains("继续决定下一个动作"))
    }

    @Test("决策回放 JSON:参数排序稳定,tool=null 形状合法")
    func decisionEncoding() throws {
        let json = GLMThinking.encodeDecision(AgentDecision(say: "好", tool: nil, args: [:]))
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(obj["tool"] is NSNull)
        let json2 = GLMThinking.encodeDecision(AgentDecision(say: "开", tool: "open_app", args: ["b": "2", "a": "1"]))
        #expect(json2.contains("\"a\":\"1\""))  // 字典序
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
        #expect(GLMThinking.resolveAPIKey(environment: ["ZAI_API_KEY": "sk-env"], zshrcPath: zshrc.path) == "sk-env")
    }
}
