import Foundation
import Testing
@testable import WebAccess

/// 用 URLProtocol 在进程内顶替网络:验真传输的跳转、上限与超时规矩,一个包也不发出去
private final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let client else { return }
        if url.path() == "/redirect" {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": "https://stub.test/secret"])!
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "https://stub.test/secret")!),
                               redirectResponse: response)
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(self)
            return
        }
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                           cacheStoragePolicy: .notAllowed)
        let chunk = Data(repeating: 0x61, count: 1 << 20)
        for _ in 0..<(url.path() == "/huge" ? 6 : 1) { client.urlProtocol(self, didLoad: chunk) }
        client.urlProtocolDidFinishLoading(self)
    }
}

@Suite("联网的传输", .timeLimit(.minutes(1)))
struct WebTransportTests {
    private let transport = URLSessionWebTransport(protocolClasses: [StubProtocol.self])

    private func request(_ text: String) -> URLRequest {
        URLRequest(url: URL(string: text)!, timeoutInterval: 10)
    }

    @Test("不跟重定向")
    func noRedirect() async throws {
        let response = try await transport.send(request("https://stub.test/redirect"))
        #expect(response.status == 302)
    }

    @Test("响应超过 5 MB 就断")
    func sizeLimit() async throws {
        #expect(try await transport.send(request("https://stub.test/ok")).body.count == 1 << 20)
        await #expect(throws: WebTransportError.tooLarge) { try await transport.send(request("https://stub.test/huge")) }
    }

    @Test("http 只许本机回环")
    func insecure() async throws {
        await #expect(throws: WebTransportError.insecure) { try await transport.send(request("http://stub.test/ok")) }
        #expect(try await transport.send(request("http://127.0.0.1:1/ok")).status == 200)
    }
}
