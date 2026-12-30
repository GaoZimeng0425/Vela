import AgentCore
import Foundation
import Testing
@testable import Provider

/// 客户端给错误贴的中立分类(ADR-0026 4.1)、服务端要求的重试等待、两个新请求参数。
/// 只翻译,不改抛出的错本身——现有的错误文案与重试一次的规矩由原来的测试兜着
@Suite("模型出错分类与请求参数", .timeLimit(.minutes(5)))
struct ModelFailureClassificationTests {
    private static let url = URL(string: "https://x")!

    private static func http(_ status: Int, headers: [String: String]? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    private static func lines(_ items: [String]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for item in items { continuation.yield(item) }
            continuation.finish()
        }
    }

    private static func request(_ config: OpenAICompatibleClient.Config) throws -> [String: Any] {
        let client = OpenAICompatibleClient(config: config, transport: { _ in (Self.lines([]), Self.http(200)) })
        let body = try client.buildRequest(ModelRequest(system: "s", items: [.user("x")]))
        return try #require(JSONSerialization.jsonObject(with: body.httpBody ?? Data()) as? [String: Any])
    }

    @Test("每一种错归到一路:网络、5xx、429、超时、空响应值得重试;其余 4xx、取消不值得;上下文超长单独一路")
    func kinds() {
        let cases: [(Error, ModelFailure)] = [
            (ModelError.transportFailed("连不上"), ModelFailure(kind: .network)),
            (ModelError.timedOut, ModelFailure(kind: .timedOut)),
            (ModelError.http(503, "busy"), ModelFailure(kind: .server)),
            (ModelError.http(429, "slow down"), ModelFailure(kind: .rateLimited)),
            (ModelError.http(401, "bad key"), ModelFailure(kind: .rejected)),
            (ModelError.emptyReply, ModelFailure(kind: .emptyReply)),
            (ModelError.badResponse("输出被截断(max_tokens 不够)"), ModelFailure(kind: .rejected)),
            (ModelError.noAPIKey, ModelFailure(kind: .rejected)),
            (ContextWindowExceeded(detail: "超长"), ModelFailure(kind: .overflow)),
            (ModelStreamIncomplete(), ModelFailure(kind: .streamBroke)),
            (CancellationError(), ModelFailure(kind: .cancelled)),
            (NSError(domain: "x", code: 1), ModelFailure(kind: .rejected)),
        ]
        for (error, expected) in cases {
            #expect(modelFailure(of: error) == expected, "\(error)")
        }
        let retryable: [ModelFailure.Kind] = [.network, .server, .rateLimited, .timedOut, .streamBroke, .emptyReply]
        let final: [ModelFailure.Kind] = [.rejected, .quota, .overflow, .cancelled]
        #expect(retryable.allSatisfy { ModelFailure(kind: $0).isRetryable })
        #expect(final.allSatisfy { !ModelFailure(kind: $0).isRetryable })
    }

    @Test("429 里藏着不值得重试的:欠费、套餐到期、没权限、用量到顶单归一路,自己那一次重试也不做;调用太快、平台过载、认不出业务码的照旧值得重试")
    func quotaErrorsAreFinal() {
        let body = { (code: String) in "{\"error\":{\"code\":\"\(code)\",\"message\":\"x\"}}" }
        let terminal = ["1113", "1308", "1309", "1310", "1311", "1314", "1315", "1316", "1317", "1318", "1319", "1320", "1321"]
        for code in terminal {
            let error = ModelError.http(429, body(code))
            #expect(modelFailure(of: error) == ModelFailure(kind: .quota), "\(code)")
            #expect(!error.isRetryable, "\(code)")
        }
        for code in ["1302", "1305", "1313"] {
            #expect(modelFailure(of: ModelError.http(429, body(code))) == ModelFailure(kind: .rateLimited), "\(code)")
            #expect(ModelError.http(429, body(code)).isRetryable, "\(code)")
        }
        // 业务码是数字也认;认不出业务码的照旧按 429 值得重试;只在 429 里认,5xx 带着同样的码照旧是服务端出错
        #expect(modelFailure(of: ModelError.http(429, "{\"error\":{\"code\":1308}}")) == ModelFailure(kind: .quota))
        #expect(modelFailure(of: ModelError.http(429, "slow down")) == ModelFailure(kind: .rateLimited))
        #expect(modelFailure(of: ModelError.http(429, "not json")) == ModelFailure(kind: .rateLimited))
        #expect(modelFailure(of: ModelError.http(503, body("1308"))) == ModelFailure(kind: .server))
        // 响应头要求等也不理:这一路不重试
        #expect(modelFailure(of: ModelError.http(429, body("1308"), retryAfter: .seconds(3))) == ModelFailure(kind: .quota))
    }

    @Test("服务端在响应头里要求等多久:秒数、时间点都认;没给、认不得、已过去的为 nil;天文数字按一天算")
    func retryAfterHeader() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": "3"]), now: now) == .seconds(3))
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": "1.5"]), now: now) == .milliseconds(1500))
        let httpDate = DateFormatter.retryAfter.string(from: now.addingTimeInterval(90))
        let parsed = OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": httpDate]), now: now)
        // 时间点只写到秒:算出来是 89–90 秒之间
        #expect(parsed.map { abs($0.components.seconds - 90) <= 1 } == true)
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429), now: now) == nil)
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": "soon"]), now: now) == nil)
        let past = DateFormatter.retryAfter.string(from: now.addingTimeInterval(-60))
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": past]), now: now) == nil)
        // 时间点在一天以上也按一天算
        let far = DateFormatter.retryAfter.string(from: now.addingTimeInterval(3 * 86_400))
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": far]), now: now) == .seconds(86_400))
        // 天文数字按一天算(不崩);负数当没给
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": "1e300"]), now: now) == .seconds(86_400))
        #expect(OpenAICompatibleClient.retryAfter(Self.http(429, headers: ["Retry-After": "-5"]), now: now) == nil)
    }

    @Test("抛出来的 429 带着服务端要求的等待;文案不变")
    func rateLimitCarriesWait() async {
        let client = OpenAICompatibleClient(config: .init(apiKey: "k")) { _ in
            (Self.lines(["boom"]), Self.http(429, headers: ["Retry-After": "7"]))
        }
        do {
            for try await _ in client.stream(ModelRequest(system: "s", items: [.user("x")])) {}
            Issue.record("应当抛错")
        } catch let error as ModelError {
            #expect(error == ModelError.http(429, "boom", retryAfter: .seconds(7)))
            #expect(error.description == "模型返回 HTTP 429:boom")
            #expect(modelFailure(of: error) == ModelFailure(kind: .rateLimited, retryAfter: .seconds(7)))
        } catch {
            Issue.record("意外错误类型 \(error)")
        }
    }

    @Test("请求参数:输出上限照配置;保留式思考默认不带,开了才带 thinking.clear_thinking: false")
    func requestParameters() throws {
        let plain = try Self.request(.init(apiKey: "k"))
        #expect(plain["max_tokens"] as? Int == 2048)
        #expect(plain["thinking"] == nil)
        var kept = OpenAICompatibleClient.Config(apiKey: "k")
        kept.maxTokens = 4096
        kept.clearThinking = true
        let body = try Self.request(kept)
        #expect(body["max_tokens"] as? Int == 4096)
        #expect((body["thinking"] as? [String: Any])?["clear_thinking"] as? Bool == false)
    }

    @Test("工具上的两个声明不下发给模型")
    func declarationsStayOffline() throws {
        let spec = ToolSpec(name: "look", description: "看", parameters: [], needsFreshObservation: false, runsConcurrently: true)
        let json = try JSONSerialization.data(withJSONObject: OpenAICompatibleClient.toolsArray([spec]))
        let text = String(decoding: json, as: UTF8.self)
        #expect(!text.contains("needsFreshObservation") && !text.contains("runsConcurrently"))
    }
}
