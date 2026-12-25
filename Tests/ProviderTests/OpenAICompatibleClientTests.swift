import AgentCore
import Foundation
import Testing
import TestTempRoot
@testable import Provider

/// OpenAI 兼容客户端:中立会话 → 线上消息(时序/回放/转义)、响应解析、重试与取消,
/// 传输层注入固定应答,不打真网。
@Suite("OpenAICompatibleClient", .timeLimit(.minutes(1)))
struct OpenAICompatibleClientTests {
    // MARK: - 工具

    /// 一组 SSE chunk(choices[0].delta …)→ data: 行 + [DONE]。
    private static func sse(_ deltas: [[String: Any]], finish: String? = "stop") -> [String] {
        var lines = deltas.map { delta -> String in
            let obj: [String: Any] = ["choices": [["index": 0, "delta": delta]]]
            return "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
        }
        if let finish {
            let obj: [String: Any] = ["choices": [["index": 0, "delta": [:], "finish_reason": finish]]]
            lines.append("data: " + String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self))
        }
        lines.append("data: [DONE]")
        return lines
    }

    private static func callDelta(index: Int, id: String? = nil, name: String? = nil, arguments: String? = nil) -> [String: Any] {
        var function: [String: Any] = [:]
        if let name { function["name"] = name }
        if let arguments { function["arguments"] = arguments }
        var call: [String: Any] = ["index": index, "function": function]
        if let id { call["id"] = id; call["type"] = "function" }
        return ["tool_calls": [call]]
    }

    private static func lines(_ items: [String]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for item in items { continuation.yield(item) }
            continuation.finish()
        }
    }

    private static func ok(_ items: [String]) -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        (lines(items), HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    private static func client(_ transport: @escaping OpenAICompatibleClient.Transporting) -> OpenAICompatibleClient {
        OpenAICompatibleClient(config: .init(apiKey: "k"), transport: transport)
    }

    /// 收集一次 stream 的全部事件。
    private static func collect(_ client: OpenAICompatibleClient) async throws -> [ModelEvent] {
        var events: [ModelEvent] = []
        for try await event in client.stream(ModelRequest(system: "s", items: [.user("x")])) {
            events.append(event)
        }
        return events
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

    // MARK: - 流式解析

    @Test("文本流:逐片 textDelta,结束原因在 done 之前报一次,最后 done 带完整文本;reasoning_content 不外泄")
    func streamsText() async throws {
        let events = try await Self.collect(Self.client { _ in
            Self.ok(Self.sse([["reasoning_content": "想一想"], ["content": "都办"], ["content": "好了"]]))
        })
        #expect(events == [.textDelta("都办"), .textDelta("好了"), .finished(.stop), .done(AssistantMessage(text: "都办好了"))])
    }

    @Test("接口回报的用量:结束之前报一次,两种字段形状都认;没回报就没有这一档")
    func reportsUsage() async throws {
        func events(_ extra: String) async throws -> [ModelEvent] {
            try await Self.collect(Self.client { _ in
                Self.ok(Self.sse([["content": "好"]], finish: "stop").dropLast() + ["data: " + extra, "data: [DONE]"])
            })
        }
        // 智谱文档的形状:输入、输出、合计在顶上,缓存与思考在明细对象里
        let detailed = try await events(
            #"{"usage":{"prompt_tokens":120,"completion_tokens":30,"total_tokens":150,"prompt_tokens_details":{"cached_tokens":80},"completion_tokens_details":{"reasoning_tokens":12}}}"#)
        #expect(detailed == [.textDelta("好"), .finished(.stop),
                             .usage(TokenUsage(input: 120, output: 30, cachedInput: 80, reasoningOutput: 12, total: 150)),
                             .done(AssistantMessage(text: "好"))])
        // 旧写法:明细放在顶上;合计没报就按输入加输出算
        let flat = try await events(#"{"usage":{"prompt_tokens":7,"completion_tokens":2,"cached_tokens":5,"reasoning_tokens":1}}"#)
        #expect(flat.contains(.usage(TokenUsage(input: 7, output: 2, cachedInput: 5, reasoningOutput: 1, total: 9))))
        // 没有两项必需的数字、或者拿布尔冒充数字:当没回报
        let partial = try await events(#"{"usage":{"prompt_tokens":7}}"#)
        #expect(!partial.contains { if case .usage = $0 { true } else { false } })
        let boolean = try await events(#"{"usage":{"prompt_tokens":true,"completion_tokens":2}}"#)
        #expect(!boolean.contains { if case .usage = $0 { true } else { false } })
    }

    @Test("结束原因整理成中立形态;认不得的原样留着")
    func finishReasons() async throws {
        // 被安全策略拦下的照旧抛错、不交付(下面那条测试),这里只看交付出来的几种
        for (wire, reason) in [("tool_calls", ModelFinishReason.toolCalls), ("function_call", .toolCalls),
                               ("content_filter", .contentFilter), ("stop", .stop), ("length", .length), ("mystery", .unknown("mystery"))] {
            let events = try await Self.collect(Self.client { _ in Self.ok(Self.sse([["content": "好"]], finish: wire)) })
            #expect(events.contains(.finished(reason)), "\(wire)")
        }
    }

    @Test("抛错的那次尝试不外泄用量与结束原因:被拦下的回复只抛错,不交付")
    func failedAttemptLeaksNoTrailer() async {
        let client = Self.client { _ in
            Self.ok(Self.sse([Self.callDelta(index: 0, id: "a", name: "press_key", arguments: #"{"key":"enter"}"#)], finish: "sensitive")
                .dropLast() + [#"data: {"usage":{"prompt_tokens":10,"completion_tokens":20,"total_tokens":30}}"#, "data: [DONE]"])
        }
        var seen: [ModelEvent] = []
        do {
            for try await event in client.stream(ModelRequest(system: "s", items: [.user("x")])) { seen.append(event) }
            Issue.record("应当抛错")
        } catch is ModelError {
        } catch {
            Issue.record("意外错误类型 \(error)")
        }
        #expect(!seen.contains { if case .usage = $0 { true } else { false } })
        #expect(!seen.contains { if case .finished = $0 { true } else { false } })
    }

    @Test("首个增量之前失败重试成功:用量与结束原因只报成功那一次的")
    func retryReportsTrailerOnce() async throws {
        let counter = Counter()
        let client = Self.client { _ in
            counter.next() == 1
                ? (Self.lines(["data: x"]), HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
                : Self.ok(Self.sse([["content": "好"]], finish: "stop").dropLast()
                    + [#"data: {"usage":{"prompt_tokens":1,"completion_tokens":2,"total_tokens":3}}"#, "data: [DONE]"])
        }
        let events = try await Self.collect(client)
        #expect(events == [.textDelta("好"), .finished(.stop), .usage(TokenUsage(input: 1, output: 2, total: 3)),
                           .done(AssistantMessage(text: "好"))])
    }

    @Test("tool_calls 分片:按 index 拼接(首片带 id+name),多个调用都保留,参数类型保真")
    func streamsToolCalls() async throws {
        let events = try await Self.collect(Self.client { _ in
            Self.ok(Self.sse([
                ["content": "好的"],
                Self.callDelta(index: 0, id: "a", name: "open_app", arguments: ""),
                Self.callDelta(index: 0, arguments: #"{"name":"#),
                Self.callDelta(index: 1, id: "b", name: "click"),
                Self.callDelta(index: 0, arguments: #""微信"}"#),
                Self.callDelta(index: 1, arguments: #"{"x":100,"y":200.5}"#),
            ], finish: "tool_calls"))
        })
        guard case .done(let message) = events.last else { Issue.record("缺 done"); return }
        #expect(message.text == "好的")
        #expect(message.calls.map(\.id) == ["a", "b"])
        #expect(message.calls[0].string("name") == "微信")
        #expect(message.calls[1].arguments["x"] == .number(100))
        #expect(message.calls[1].number("y") == 200.5)
    }

    @Test("arguments 非法 JSON:降级为空对象(工具按缺参报错),不丢调用")
    func badArguments() async throws {
        let events = try await Self.collect(Self.client { _ in
            Self.ok(Self.sse([Self.callDelta(index: 0, id: "a", name: "open_app", arguments: "{oops")], finish: "tool_calls"))
        })
        guard case .done(let message) = events.last else { Issue.record("缺 done"); return }
        #expect(message.calls.first?.arguments == .object([:]))
    }

    @Test("finish_reason 异常:sensitive / network_error 抛错,绝不执行被拦截的调用(评审 M1)")
    func abnormalFinishReasons() async {
        for reason in ["sensitive", "network_error"] {
            let client = Self.client { _ in
                Self.ok(Self.sse([Self.callDelta(index: 0, id: "a", name: "press_key", arguments: #"{"key":"enter"}"#)], finish: reason))
            }
            await #expect(throws: ModelError.self, "\(reason)") { _ = try await Self.collect(client) }
        }
    }

    @Test("输出被截断(finish_reason = length):回复照常交付,带上结束原因与用量;调用留不留由循环定(ADR-0026 4.2)")
    func truncatedReplyIsDelivered() async throws {
        let client = Self.client { _ in
            Self.ok(Self.sse([["content": "先看一眼"],
                              Self.callDelta(index: 0, id: "a", name: "press_key", arguments: #"{"key":"#)], finish: "length")
                    .dropLast() + [#"data: {"usage":{"prompt_tokens":10,"completion_tokens":20,"total_tokens":30}}"#, "data: [DONE]"])
        }
        let events = try await Self.collect(client)
        #expect(events.contains(.finished(.length)))
        #expect(events.contains(.usage(TokenUsage(input: 10, output: 20, total: 30))))
        guard case .done(let message) = events.last else { Issue.record("缺 done"); return }
        #expect(message.text == "先看一眼")
        #expect(message.calls.map(\.id) == ["a"]) // 写了一半的调用原样交给循环,由循环全部丢掉
    }

    @Test("输出被截断、又一个字都没有:算空响应,不交付")
    func truncatedAndEmpty() async {
        let client = Self.client { _ in Self.ok(Self.sse([], finish: "length")) }
        await #expect(throws: ModelError.self) { _ = try await Self.collect(client) }
    }

    @Test("流既无 finish_reason 也无 [DONE] 就结束 = 中途断了,不能把半句当成最终回答")
    func streamWithoutEndMarker() async {
        let client = Self.client { _ in
            let line = Self.sse([["content": "我先打开终"]], finish: nil)[0]
            return Self.ok([line])
        }
        await #expect(throws: ModelError.self) { _ = try await Self.collect(client) }
    }

    @Test("200 里的错误 JSON:报出端点给的原因")
    func errorPayloadIn200() async {
        let client = Self.client { _ in
            Self.ok([#"data: {"error":{"code":"1301","message":"内容不合规"}}"#, "data: [DONE]"])
        }
        do {
            _ = try await Self.collect(client)
            Issue.record("应当抛错")
        } catch let error as ModelError {
            #expect(error.description.contains("内容不合规"))
        } catch {
            Issue.record("意外错误类型 \(error)")
        }
    }

    @Test("分片缺 index 但 id 变了:按新调用处理,不合并(评审 L2)")
    func fragmentsWithoutIndex() async throws {
        let events = try await Self.collect(Self.client { _ in
            Self.ok(Self.sse([
                ["tool_calls": [["id": "a", "function": ["name": "open_app", "arguments": #"{"name":"微信"}"#]]]],
                ["tool_calls": [["id": "b", "function": ["name": "press_key", "arguments": #"{"key":"enter"}"#]]]],
            ], finish: "tool_calls"))
        })
        guard case .done(let message) = events.last else { Issue.record("缺 done"); return }
        #expect(message.calls.map(\.id) == ["a", "b"])
        #expect(message.calls[0].string("name") == "微信")
    }

    @Test("空回复(无文本无调用)→ 单独一档 emptyReply,不伪装收口;文案不变,分类也是「空响应」")
    func emptyReplyThrows() async {
        do {
            _ = try await Self.collect(Self.client { _ in Self.ok(Self.sse([])) })
            Issue.record("应当抛错")
        } catch let error as ModelError {
            #expect(error == .emptyReply)
            #expect(error.description == "模型响应无法解析:既无文本也无工具调用")
            #expect(modelFailure(of: error) == ModelFailure(kind: .emptyReply))
        } catch {
            Issue.record("意外错误类型 \(error)")
        }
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

    @Test("首轮:system + user(指令) + user(观察,带图) ;tools 进请求体;带图不换模型名(去处由 ImageRoutingModel 定)")
    func firstRoundRequest() throws {
        let client = OpenAICompatibleClient(config: .init(apiKey: "k"))
        let request = ModelRequest(system: "sys", items: [
            .user("用户说:打开微信"),
            .observation(Observation(text: "前台:Safari", imageJPEG: Data([1]))),
        ], tools: specs)
        let body = try body(of: try client.buildRequest(request))
        #expect(body["model"] as? String == "glm-5.3")
        #expect(body["tools"] != nil)
        #expect(body["stream"] as? Bool == true)
        #expect(body["tool_stream"] as? Bool == true) // GLM:流式分片下发工具调用
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "user", "user"])
        let parts = try #require(messages[2]["content"] as? [[String: Any]])
        #expect(parts.first?["type"] as? String == "image_url")
        #expect(parts.last?["text"] as? String == "前台:Safari")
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

    @Test("思考强度:nil 不传;设了就带 reasoning_effort")
    func reasoningEffort() throws {
        let request = ModelRequest(system: "s", items: [.user("hi")])
        #expect(try body(of: try OpenAICompatibleClient(config: .init(apiKey: "k")).buildRequest(request))["reasoning_effort"] == nil)
        var config = OpenAICompatibleClient.Config(apiKey: "k")
        config.reasoningEffort = "low"
        #expect(try body(of: try OpenAICompatibleClient(config: config).buildRequest(request))["reasoning_effort"] as? String == "low")
    }

    @Test("思考强度现读:给了来源就每次请求现问它(盖过固定值),中途改档下一次请求就用新档")
    func reasoningEffortReadPerRequest() throws {
        let request = ModelRequest(system: "s", items: [.user("hi")])
        let current = EffortBox("low")
        var config = OpenAICompatibleClient.Config(apiKey: "k")
        config.reasoningEffort = "max"
        config.reasoningEffortSource = { current.value }
        let client = OpenAICompatibleClient(config: config)
        #expect(try body(of: try client.buildRequest(request))["reasoning_effort"] as? String == "low")
        current.value = "high"
        #expect(try body(of: try client.buildRequest(request))["reasoning_effort"] as? String == "high")
        current.value = nil
        #expect(try body(of: try client.buildRequest(request))["reasoning_effort"] == nil)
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
        #expect(assistant["content"] is NSNull) // 空文本 → null(部分端点拒收空串)
        let calls = try #require(assistant["tool_calls"] as? [[String: Any]])
        #expect(calls[0]["id"] as? String == "call_9")
        let arguments = try #require((calls[0]["function"] as? [String: Any])?["arguments"] as? String)
        #expect(JSONValue.parse(arguments) == tricky.arguments) // 旧 encodeArgs 在这里会产出非法 JSON

        #expect(messages[3]["tool_call_id"] as? String == "call_9")
        #expect((messages[3]["content"] as? String)?.contains("已输入") == true)
        #expect(messages[4]["content"] as? String == "最新屏幕")
    }

    // MARK: - 全链(注入传输)

    @Test("HTTP 非 200 重试一次后仍败 → 可读错误(带响应体)")
    func httpErrorAfterRetry() async {
        let counter = Counter()
        let client = Self.client { _ in
            _ = counter.next()
            let bad = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Self.lines(["boom"]), bad)
        }
        await #expect(throws: ModelError.http(500, "boom")) { _ = try await Self.collect(client) }
        #expect(counter.count == 2)
    }

    @Test("传输失败重试一次后成功")
    func transportRetry() async throws {
        let counter = Counter()
        let client = Self.client { _ in
            if counter.next() == 1 { throw URLError(.notConnectedToInternet) }
            return Self.ok(Self.sse([["content": "好了"]]))
        }
        let message = try await client.complete(ModelRequest(system: "s", items: [.user("x")]))
        #expect(message.text == "好了")
        #expect(counter.count == 2)
    }

    @Test("已吐出增量后中途断流:不重试(否则面板文字重复),直接报错")
    func midStreamFailureNotRetried() async {
        let counter = Counter()
        let client = Self.client { _ in
            _ = counter.next()
            let stream = AsyncThrowingStream<String, Error> { continuation in
                continuation.yield(Self.sse([["content": "一半"]], finish: nil)[0])
                continuation.finish(throwing: URLError(.networkConnectionLost))
            }
            return (stream, HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: ModelError.self) { _ = try await Self.collect(client) }
        #expect(counter.count == 1)
    }

    @Test("4xx 与超时不重试;429 重试一次")
    func retryPolicy() async {
        for (code, expectedCalls) in [(401, 1), (400, 1), (429, 2)] {
            let counter = Counter()
            let client = Self.client { _ in
                _ = counter.next()
                let response = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (Self.lines(["err"]), response)
            }
            await #expect(throws: ModelError.http(code, "err")) { _ = try await Self.collect(client) }
            #expect(counter.count == expectedCalls, "HTTP \(code)")
        }
        let counter = Counter()
        let client = Self.client { _ in
            _ = counter.next()
            throw URLError(.timedOut)
        }
        await #expect(throws: ModelError.timedOut) { _ = try await Self.collect(client) }
        #expect(counter.count == 1)
    }

    @Test("取消:不重试,直接冒泡 CancellationError")
    func cancellationNotRetried() async {
        let counter = Counter()
        let client = Self.client { _ in
            _ = counter.next()
            throw CancellationError()
        }
        await #expect(throws: CancellationError.self) { _ = try await Self.collect(client) }
        #expect(counter.count == 1)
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

        let zshrc = TestTempRoot.url.appendingPathComponent("vela-test-\(UUID().uuidString).zshrc")
        try "export ZAI_API_KEY=\"sk-from-zshrc\"\n".write(to: zshrc, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: zshrc) }
        #expect(APIKeys.resolveZAI(environment: [:], zshrcPath: zshrc.path) == "sk-from-zshrc")
    }

    @Test("取走 key 之后进程环境里就没有它了:Vela 起的子进程(模型跑的命令、挂钩、本地 MCP server)读不到")
    func takingTheKeyKeepsItFromChildProcesses() throws {
        let before = ProcessInfo.processInfo.environment["ZAI_API_KEY"]
        defer { if let before { setenv("ZAI_API_KEY", before, 1) } else { unsetenv("ZAI_API_KEY") } }
        setenv("ZAI_API_KEY", "sk-take-me", 1)

        #expect(APIKeys.takeZAI(zshrcPath: "/nonexistent") == "sk-take-me")

        #expect(ProcessInfo.processInfo.environment["ZAI_API_KEY"] == nil)
        let child = Process()
        let output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        child.standardOutput = output
        try child.run()
        let listing = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        // 先算成真假再断言:断言失败时会把左边的值打出来,那是跑测试的人的整份环境,里面可能有别的密钥
        let listed = listing.contains("PATH=")
        let leaked = listing.contains("sk-take-me")
        #expect(listed)
        #expect(!leaked)
    }

    @Test("接口没给调用 id:兜底 id 带随机串,同名的两个调用也不撞")
    func fallbackCallIDsDiffer() async throws {
        let events = try await Self.collect(Self.client { _ in
            Self.ok(Self.sse([
                Self.callDelta(index: 0, name: "click", arguments: "{}"),
                Self.callDelta(index: 1, name: "click", arguments: "{}"),
            ], finish: "tool_calls"))
        })
        guard case .done(let message) = events.last else { Issue.record("缺 done"); return }
        #expect(message.calls.count == 2)
        #expect(message.calls.allSatisfy { $0.id.hasPrefix("call_click_") })
        #expect(message.calls[0].id != message.calls[1].id)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

/// 测试里可改的思考强度来源
private final class EffortBox: @unchecked Sendable {
    var value: String?
    init(_ value: String?) { self.value = value }
}
