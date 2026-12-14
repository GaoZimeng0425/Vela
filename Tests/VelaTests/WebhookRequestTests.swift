import Foundation
import Testing
@testable import EventCore
@testable import Vela

/// Webhook 请求的检查(不碰网络):请求头、方法与路径、长度、投递号、验签、事件
@Suite("WebhookRequest")
struct WebhookRequestTests {
    static let secret = "0123456789abcdef-secret"
    static let github = WebhookTrigger(name: "github", title: "GitHub", instruction: "看看推送要不要处理", secret: secret)
    private let webhooks = ["github": github]

    /// 拼一个请求头(不含正文)
    private func head(_ lines: [String], request: String = "POST /webhook/github HTTP/1.1") -> Data {
        Data(([request] + lines).joined(separator: "\r\n").utf8 + Data("\r\n\r\n".utf8))
    }

    private func signedLines(_ body: Data, delivery: String = "d-1") -> [String] {
        ["Host: 127.0.0.1", "Content-Length: \(body.count)", "X-Vela-Delivery: \(delivery)",
         "X-Vela-Signature: \(WebhookSignature.header(body: body, secret: Self.secret))"]
    }

    private func prepare(_ data: Data) -> Result<WebhookRequest.Prepared, WebhookResponse> {
        WebhookRequest.parseHead(data).flatMap { WebhookRequest.prepare($0, webhooks: webhooks) }
    }

    private func status(_ data: Data) -> Int? {
        if case .failure(let response) = prepare(data) { return response.status }
        return nil
    }

    @Test("签对了:产生 webhook.<名>,id = 投递号,正文带说明与 payload,不带密钥与签名")
    func validRequest() throws {
        let body = Data(#"{"ref": "main"}"#.utf8)
        let raw = head(signedLines(body))
        #expect(WebhookRequest.headerEnd(in: raw + body) == raw.count)
        let prepared = try prepare(raw).get()
        #expect(prepared.bodyLength == body.count && prepared.deliveryID == "d-1" && !prepared.expectsContinue)
        let event = try WebhookRequest.event(prepared, body: body, now: Date(timeIntervalSince1970: 100)).get()
        #expect(event.id == "d-1" && event.type == "webhook.github" && event.summary == "GitHub" && event.occurredAt == 100)
        #expect(event.body == .object(["name": .string("github"), "instruction": .string("看看推送要不要处理"),
                                       "payload": .object(["ref": .string("main")])]))
        let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        #expect(!encoded.contains(Self.secret) && !encoded.contains("sha256="))
    }

    @Test("GitHub 的头也认;正文不是 JSON 就当字符串")
    func githubHeadersAndRawBody() throws {
        let body = Data("hello".utf8)
        let raw = head(["Content-Length: 5", "X-GitHub-Delivery: gh-1",
                        "X-Hub-Signature-256: \(WebhookSignature.header(body: body, secret: Self.secret))"])
        let event = try WebhookRequest.event(try prepare(raw).get(), body: body, now: Date()).get()
        #expect(event.id == "gh-1")
        if case .object(let fields) = event.body { #expect(fields["payload"] == .string("hello")) }
    }

    @Test("签名不对、缺、篡改正文、换了密钥、写法不对:401,不产生事件")
    func badSignatures() throws {
        let body = Data(#"{"a": 1}"#.utf8)
        let prepared = try prepare(head(signedLines(body))).get()
        #expect(throws: WebhookResponse.self) { try WebhookRequest.event(prepared, body: Data(#"{"a": 2}"#.utf8), now: Date()).get() }
        for signature in [WebhookSignature.header(body: body, secret: "another-secret-0000"), "sha256=zz", "sha1=abcd",
                          "sha256=" + String(repeating: "0", count: 64), "sha256=+0" + String(repeating: "0", count: 62)] {
            let raw = head(["Content-Length: \(body.count)", "X-Vela-Delivery: d", "X-Vela-Signature: \(signature)"])
            let result = WebhookRequest.event(try prepare(raw).get(), body: body, now: Date())
            #expect(result.map(\.id) == .failure(WebhookResponse(status: 401, message: "签名不对")), "\(signature)")
        }
        #expect(status(head(["Content-Length: 2", "X-Vela-Delivery: d"])) == 401)
    }

    @Test("方法、路径、名字、长度、投递号、重复头:各回各的状态码")
    func rejections() {
        let ok = signedLines(Data("{}".utf8))
        #expect(status(head(ok, request: "GET /webhook/github HTTP/1.1")) == 405)
        #expect(status(head(ok, request: "POST /webhook/gitlab HTTP/1.1")) == 404)
        #expect(status(head(ok, request: "POST /webhook/github?x=1 HTTP/1.1")) == 404)
        #expect(status(head(ok, request: "POST /hooks/github HTTP/1.1")) == 404)
        #expect(status(head(ok, request: "POST /webhook/github HTTP/2")) == 400)
        let noLength = ok.filter { !$0.hasPrefix("Content-Length") }
        #expect(status(head(noLength)) == 411)
        #expect(status(head(noLength + ["Transfer-Encoding: chunked"])) == 400)
        #expect(status(head(noLength + ["Content-Length: \(WebhookRequest.maxBodyBytes + 1)"])) == 413)
        #expect((try? prepare(head(noLength + ["Content-Length: \(WebhookRequest.maxBodyBytes)"])).get())?.bodyLength
                == WebhookRequest.maxBodyBytes)
        #expect(status(head(noLength + ["Content-Length: -1"])) == 400)
        #expect(status(head(ok + ["Content-Length: 2"])) == 400)  // 两个 Content-Length
        #expect(status(head(ok + ["X-Vela-Signature: sha256=00"])) == 400)  // 两个签名
        let noDelivery = ok.filter { !$0.hasPrefix("X-Vela-Delivery") }
        #expect(status(head(noDelivery)) == 400)
        #expect(status(head(noDelivery + ["X-Vela-Delivery: has space"])) == 400)
        #expect(status(head(noDelivery + ["X-Vela-Delivery: " + String(repeating: "a", count: 129)])) == 400)
        #expect(status(head(ok + [" folded"])) == 400)
        #expect(status(head(ok + ["no colon"])) == 400)
    }

    @Test("Expect: 100-continue 记下;回包的字节是 HTTP/1.1 带长度、关连接")
    func continueAndResponseBytes() throws {
        let prepared = try prepare(head(signedLines(Data("{}".utf8)) + ["Expect: 100-continue"])).get()
        #expect(prepared.expectsContinue)
        #expect(String(decoding: WebhookResponse.continueBody.bytes, as: UTF8.self) == "HTTP/1.1 100 Continue\r\n\r\n")
        let text = String(decoding: WebhookResponse.accepted.bytes, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 202 Accepted\r\n") && text.contains("Connection: close") && text.hasSuffix("已收下\n"))
    }
}
