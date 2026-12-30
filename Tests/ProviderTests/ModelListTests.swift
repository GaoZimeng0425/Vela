import AgentCore
import Foundation
import Testing
@testable import Provider

@Suite("接口的模型清单", .timeLimit(.minutes(5)))
struct ModelListTests {
    private func endpoint(_ text: String = "https://api.example.com/v1") throws -> ModelEndpoint {
        try ModelEndpoint.parse(text).get()
    }

    private func list(status: Int = 200, body: String, endpoint: ModelEndpoint) async throws -> [ListedModel] {
        try await ModelList.fetch(endpoint: endpoint, apiKey: "sk-list-0123456789") { _ in (Data(body.utf8), status) }
    }

    @Test("地址:去掉 /chat/completions 后接 /models,查询串保留", arguments: [
        ("https://api.example.com/v1", "https://api.example.com/v1/models"),
        ("https://api.example.com/v1/chat/completions", "https://api.example.com/v1/models"),
        ("https://api.deepseek.com", "https://api.deepseek.com/models"),
        ("https://x.example.com/d?api-version=1", "https://x.example.com/d/models?api-version=1"),
    ])
    func url(input: String, expected: String) throws {
        #expect(ModelList.url(for: try endpoint(input)).absoluteString == expected)
    }

    @Test("请求:GET、带 key、限时 15 秒;没有 key 不带 Authorization")
    func request() async throws {
        let request = ModelList.request(endpoint: try endpoint(), apiKey: "k-123")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer k-123")
        #expect(request.timeoutInterval == 15)
        #expect(ModelList.request(endpoint: try endpoint(), apiKey: "").value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("读 data[].id,带上 OpenRouter 与 DeepSeek 报的窗口、输出、能否看图;去重、空 id 丢掉")
    func parse() async throws {
        let body = """
        {"data":[
          {"id":"a","context_length":200000,"architecture":{"input_modalities":["text","image"]},"top_provider":{"max_completion_tokens":64000}},
          {"id":"b","context_window":1048576,"max_output_tokens":393216,"input_modalities":["text"]},
          {"id":"c"},{"id":"c"},{"id":""},{"object":"model"}
        ]}
        """
        let models = try await list(body: body, endpoint: try endpoint())
        #expect(models == [
            ListedModel(id: "a", contextWindow: 200_000, maxOutputTokens: 64_000, seesImages: true),
            ListedModel(id: "b", contextWindow: 1_048_576, maxOutputTokens: 393_216, seesImages: false),
            ListedModel(id: "c"),
        ])
    }

    @Test("出错归类", arguments: [
        (401, ModelListError.unauthorized), (403, .unauthorized), (404, .unsupported), (405, .unsupported),
        (500, .http(500)), (302, .http(302)),
    ])
    func status(code: Int, expected: ModelListError) async throws {
        let target = try endpoint()
        await #expect(throws: expected) { _ = try await list(status: code, body: "sk-list-0123456789", endpoint: target) }
    }

    @Test("不是清单的回复、超时、连不上各有一句,文字里没有 key")
    func failures() async throws {
        let target = try endpoint()
        await #expect(throws: ModelListError.unreadable) { _ = try await list(body: "<html>", endpoint: target) }
        for (error, expected) in [(URLError(.timedOut), ModelListError.timedOut), (URLError(.cannotConnectToHost), .unreachable)] {
            await #expect(throws: expected) {
                _ = try await ModelList.fetch(endpoint: target, apiKey: "k") { _ in throw error }
            }
        }
        for error in [ModelListError.unauthorized, .unsupported, .timedOut, .unreachable, .tooLarge, .unreadable, .http(500)] {
            #expect(!error.description.isEmpty)
        }
    }

    @Test("真传输:超过大小上限就停;重定向不跟")
    func transport() async throws {
        let big = String(repeating: "x", count: 4_096)
        let server = try await LoopbackServer.start { "HTTP/1.1 200 OK\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n\(big)" }
        defer { server.stop() }
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/v1/models")))
        await #expect(throws: ModelListError.tooLarge) { _ = try await ModelList.urlSessionFetch(request, limit: 1_000) }
        let (data, status) = try await ModelList.urlSessionFetch(request, limit: 8_000)
        #expect(data.count == 4_096 && status == 200)

        let target = try await LoopbackServer.start { "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
        defer { target.stop() }
        let location = "http://127.0.0.1:\(target.port)/x"
        let moved = try await LoopbackServer.start {
            "HTTP/1.1 307 Moved\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        }
        defer { moved.stop() }
        let redirected = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(moved.port)/v1/models")))
        #expect(try await ModelList.urlSessionFetch(redirected, limit: 100).1 == 307)
        #expect(target.requestCount == 0)
    }

    @Test("没有 key 的请求不带 Authorization 头")
    func chatWithoutKey() throws {
        let request = try OpenAICompatibleClient(config: .init(apiKey: "")).buildRequest(.init(system: "s", items: [.user("hi")]))
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("接口回的模型名不可信:太长、带控制或格式字符、带着这次的 key 的丢掉")
    func hostileNames() async throws {
        let long = String(repeating: "a", count: 201)
        let ids = ["ok", long, "bad\\u001bname", "bidi\\u202ename", "echo-sk-list-0123456789"]
        let body = #"{"data":["# + ids.map { #"{"id":""# + $0 + #""}"# }.joined(separator: ",") + "]}"
        #expect(try await list(body: body, endpoint: try endpoint()).map(\.id) == ["ok"])
    }

    @Test("本机服务随便填的短 key 不拿来筛模型名")
    func shortKey() async throws {
        let body = #"{"data":[{"id":"qwen3:1.7b"},{"id":"phi"}]}"#
        let listed = try await ModelList.fetch(endpoint: try endpoint(), apiKey: "1") { _ in (Data(body.utf8), 200) }
        #expect(listed.map(\.id) == ["qwen3:1.7b", "phi"])
    }
}
