import Foundation
import Testing
@testable import Provider

@Suite("ModelEndpoint:从输入的文字解析接口地址")
struct ModelEndpointTests {
    private func parsed(_ text: String) throws -> ModelEndpoint {
        try ModelEndpoint.parse(text).get()
    }

    @Test("基址补上 /chat/completions;完整地址原样;有查询串时补在路径上", arguments: [
        ("https://api.example.com/v1", "https://api.example.com/v1/chat/completions"),
        ("https://api.example.com/v1/", "https://api.example.com/v1/chat/completions"),
        ("  https://open.bigmodel.cn/api/paas/v4  ", "https://open.bigmodel.cn/api/paas/v4/chat/completions"),
        ("https://api.example.com/v1/chat/completions", "https://api.example.com/v1/chat/completions"),
        ("https://api.example.com/v1/chat/completions/", "https://api.example.com/v1/chat/completions"),
        ("https://api.example.com", "https://api.example.com/chat/completions"),
        ("https://x.openai.azure.com/openai/d/m?api-version=2024-10-21",
         "https://x.openai.azure.com/openai/d/m/chat/completions?api-version=2024-10-21"),
        ("http://localhost:11434/v1", "http://localhost:11434/v1/chat/completions"),
        ("http://127.0.0.1:8080/v1", "http://127.0.0.1:8080/v1/chat/completions"),
        ("http://[::1]:8080/v1", "http://[::1]:8080/v1/chat/completions"),
    ])
    func requestURL(input: String, expected: String) throws {
        #expect(try parsed(input).requestURL.absoluteString == expected)
    }

    @Test("来源:scheme://host[:port],小写,默认端口归一", arguments: [
        ("HTTPS://API.Example.COM/V1", "https://api.example.com"),
        ("https://api.example.com:443/v1", "https://api.example.com"),
        ("https://api.example.com:8443/v1", "https://api.example.com:8443"),
        ("http://localhost:80/v1", "http://localhost"),
        ("http://[::1]:8080/v1", "http://[::1]:8080"),
    ])
    func origin(input: String, expected: String) throws {
        #expect(try parsed(input).origin == expected)
    }

    @Test("拒绝并给一句中文原因", arguments: [
        "", "   ", "api.example.com/v1", "localhost:11434", "ftp://api.example.com", "file:///etc/passwd",
        "https:///v1", "https://user:pass@api.example.com/v1", "https://user@api.example.com/v1",
        "https://api.example.com/v1#frag", "https://api.example.com/v1#", "http://api.example.com/v1",
        "http://192.168.1.3:8000/v1", "http://localhost.evil.com/v1", "https://api.exa mple.com/v1",
        "https://open.bigmodel%2ecn/v1", "https://api.example.com:0/v1", "https://api.example.com:70000/v1",
        "https://a.com:99999999999999999999/v1", "https://[::1]:99999999999999999999/v1",
        "https://api.example.com/v1?key=abc", "https://api.example.com/v1?API_KEY=abc", "https://api.example.com/v1?api-key=abc",
        "https://api.example.com/v1?apikey=abc", "https://api.example.com/v1?x=1&Token=abc",
        "https://api.example.com/v1?access_token=abc", "https://api.example.com/v1?secret=abc",
    ])
    func rejected(input: String) {
        guard case .failure(let problem) = ModelEndpoint.parse(input) else {
            Issue.record("应当拒绝:\(input)")
            return
        }
        #expect(!problem.description.isEmpty)
    }

    @Test("智谱判定看主机名本身与子域,不看是否包含", arguments: [
        ("https://open.bigmodel.cn/api/paas/v4", true),
        ("https://bigmodel.cn/v1", true),
        ("https://api.z.ai/api/paas/v4", true),
        ("https://Z.AI/v1", true),
        ("https://evil-bigmodel.cn/v1", false),
        ("https://bigmodel.cn.evil.com/v1", false),
        ("https://notz.ai/v1", false),
        ("https://z.ai.evil.com/v1", false),
        ("https://evil.com/bigmodel.cn", false),
        ("https://api.openai.com/v1", false),
    ])
    func glm(input: String, expected: Bool) throws {
        #expect(try parsed(input).isGLM == expected)
    }

    @Test("回环主机认得出")
    func loopback() throws {
        #expect(try parsed("http://[::1]:1/v1").isLoopback)
        #expect(try parsed("https://localhost/v1").isLoopback)
        #expect(try !parsed("https://api.example.com/v1").isLoopback)
    }

    @Test("默认是智谱地址")
    func defaultEndpoint() {
        #expect(ModelEndpoint.default.requestURL.absoluteString == "https://open.bigmodel.cn/api/paas/v4/chat/completions")
        #expect(ModelEndpoint.default.origin == "https://open.bigmodel.cn")
        #expect(ModelEndpoint.default.isGLM)
    }
}
