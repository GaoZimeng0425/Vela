import Foundation
import Testing
@testable import EventCore
@testable import Vela

/// Webhook 请求的检查(不碰网络):请求头、方法与路径、长度、投递号、验签、事件
@Suite("WebhookRequest", .timeLimit(.minutes(1)))
struct WebhookRequestTests {
    static let secret = "0123456789abcdef-secret"
    static let github = WebhookTrigger(name: "github", title: "GitHub", instruction: "看看推送要不要处理", secret: secret)
    private let webhooks = ["github": github]

    /// 拼一个请求头(不含正文)
    private func head(_ lines: [String], request: String = "POST /webhook/github HTTP/1.1") -> Data {
        Data(([request] + lines).joined(separator: "\r\n").utf8 + Data("\r\n\r\n".utf8))
    }

    @Test("正文嵌套超过 64 层:400,不解码")
    func deepBody() throws {
        let body = Data((String(repeating: "[", count: 5000) + String(repeating: "]", count: 5000)).utf8)
        let parsed = try WebhookRequest.parseHead(head(signedLines(body))).get()
        let prepared = try WebhookRequest.prepare(parsed, webhooks: webhooks).get()
        guard case .failure(let response) = WebhookRequest.event(prepared, body: body, now: Date()) else {
            Issue.record("收下了")
            return
        }
        #expect(response.status == 400)
        #expect(WebhookResponse.busy.retryAfter != nil && WebhookResponse.unavailable.retryAfter != nil)
    }

    @Test("纯文本正文里没配对的括号不算嵌套,照字符串收;带 0x00 的 400")
    func plainTextBrackets() throws {
        func response(_ body: Data) throws -> Int {
            let parsed = try WebhookRequest.parseHead(head(signedLines(body))).get()
            let prepared = try WebhookRequest.prepare(parsed, webhooks: webhooks).get()
            if case .failure(let response) = WebhookRequest.event(prepared, body: body, now: Date()) { return response.status }
            return 202
        }
        #expect(try response(Data(("日志: " + String(repeating: "[{", count: 200)).utf8)) == 202)
        #expect(try response(Data((" \n" + String(repeating: "[", count: 200)).utf8)) == 400)
        #expect(try response(try #require("[1]".data(using: .utf16LittleEndian))) == 400)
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
        #expect(event.id == "github/d-1" && event.type == "webhook.github" && event.summary == "GitHub" && event.occurredAt == 100)
        #expect(event.body == .object(["name": .string("github"), "instruction": .string("看看推送要不要处理"),
                                       "payload": .object(["ref": .string("main")])]))
        let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        #expect(!encoded.contains(Self.secret) && !encoded.contains("sha256="))
    }

    @Test("GitHub 的头也认;正文不是 JSON 就当字符串")
    func githubHeadersAndRawBody() throws {
        let body = Data("hello".utf8)
        let raw = head(["Host: localhost:47800", "Content-Length: 5", "X-GitHub-Delivery: gh-1",
                        "X-Hub-Signature-256: \(WebhookSignature.header(body: body, secret: Self.secret))"])
        let event = try WebhookRequest.event(try prepare(raw).get(), body: body, now: Date()).get()
        #expect(event.id == "github/gh-1")
        if case .object(let fields) = event.body { #expect(fields["payload"] == .string("hello")) }
    }

    @Test("签名不对、篡改正文、换了密钥:读完正文后 401;签名头缺或写法不对:读正文之前就 401")
    func badSignatures() throws {
        let body = Data(#"{"a": 1}"#.utf8)
        let prepared = try prepare(head(signedLines(body))).get()
        #expect(throws: WebhookResponse.self) { try WebhookRequest.event(prepared, body: Data(#"{"a": 2}"#.utf8), now: Date()).get() }
        let base = ["Host: 127.0.0.1", "Content-Length: \(body.count)", "X-Vela-Delivery: d"]
        for signature in [WebhookSignature.header(body: body, secret: "another-secret-0000"), "sha256=" + String(repeating: "0", count: 64)] {
            let result = WebhookRequest.event(try prepare(head(base + ["X-Vela-Signature: \(signature)"])).get(), body: body, now: Date())
            #expect(result.map(\.id) == .failure(WebhookResponse(status: 401, message: "签名不对")))
        }
        for signature in ["sha256=zz", "sha1=abcd", "sha256=" + String(repeating: "0", count: 62),
                          "sha256=+0" + String(repeating: "0", count: 62), "SHA256=" + String(repeating: "0", count: 64)] {
            #expect(status(head(base + ["X-Vela-Signature: \(signature)"])) == 401, "\(signature)")
        }
        #expect(status(head(base)) == 401)
    }

    @Test("两个 webhook 用同一个投递号:事件 id 带名字,互不顶替")
    func deliveryIDScopedByName() throws {
        let other = WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: Self.secret)
        let both = ["github": Self.github, "ci": other]
        let body = Data("{}".utf8)
        let ids = try ["github", "ci"].map { name in
            let raw = head(signedLines(body, delivery: "same"), request: "POST /webhook/\(name) HTTP/1.1")
            let prepared = try WebhookRequest.parseHead(raw).flatMap { WebhookRequest.prepare($0, webhooks: both) }.get()
            return try WebhookRequest.event(prepared, body: body, now: Date()).get().id
        }
        #expect(ids == ["github/same", "ci/same"])
    }

    @Test("请求头里的裸 CR、裸 LF、控制字符:400;HTAB 可以")
    func controlCharacters() {
        let ok = signedLines(Data("{}".utf8))
        #expect(status(head(ok + ["X-Note: a\rb"])) == 400)
        #expect(status(head(ok + ["X-Note: a\nb"])) == 400)
        #expect(status(head(ok + ["X-Note: a\u{0}b"])) == 400)
        #expect(status(head(ok + ["X-Note: a\u{7F}b"])) == 400)
        #expect(status(head(ok + ["X-Note: a\tb"])) == nil)
    }

    @Test("Host 认 127.0.0.1 / localhost(可带端口)与配置 hosts 里的域名:缺了 400,别的 421 且不回显")
    func hostHeader() {
        let rest = signedLines(Data("{}".utf8)).filter { !$0.hasPrefix("Host") }
        for host in ["127.0.0.1", "127.0.0.1:47800", "localhost", "LOCALHOST:1"] {
            #expect(status(head(rest + ["Host: \(host)"])) == nil, "\(host)")
        }
        for host in ["evil.example", "evil.example:47800", "127.0.0.1.evil", "localhost:", "localhost:abc", "[::1]:47800", "0.0.0.0"] {
            #expect(status(head(rest + ["Host: \(host)"])) == 421, "\(host)")
        }
        #expect(status(head(rest)) == 400)
        #expect(status(head(rest + ["Host: localhost", "Host: localhost"])) == 400)
        #expect(!WebhookRequest.misdirected.message.contains("evil"))

        let hosts = ["abc.ngrok.app", "pinned.example:8443"]
        func allowed(_ host: String) -> Bool {
            let parsed = WebhookRequest.parseHead(head(rest + ["Host: \(host)"]))
                .flatMap { WebhookRequest.prepare($0, webhooks: webhooks, hosts: hosts) }
            if case .success = parsed { return true }
            return false
        }
        #expect(allowed("abc.ngrok.app") && allowed("ABC.ngrok.APP:443") && allowed("pinned.example:8443"))
        #expect(!allowed("x.abc.ngrok.app") && !allowed("ngrok.app") && !allowed("pinned.example") && !allowed("pinned.example:80"))
        // 端口按数字比;越界的端口不认
        #expect(allowed("pinned.example:08443") && !allowed("abc.ngrok.app:0") && !allowed("localhost:65536"))
        // 含非 ASCII 的不认(全角字母、开尔文符号 U+212A 小写后会变成 k)
        #expect(!allowed("ａbc.ngrok.app") && !WebhookRequest.isAllowedHost("\u{212A}.example", hosts: ["k.example"]))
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
        #expect(status(head(ok + ["Content-Length: 2"])) == 400) // 两个 Content-Length
        #expect(status(head(ok + ["X-Vela-Signature: sha256=00"])) == 400) // 两个签名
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
