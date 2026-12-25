import EventCore
import Foundation
import Plugins

/// 本机 HTTP 入口(Webhook、插件)的一个回包:状态码 + 一句给调用方看的说明,或一段 JSON。HTTP/1.1,每次回完就关连接。
struct WebhookResponse: Error, Sendable, Equatable {
    let status: Int
    let message: String
    /// 带上 `Retry-After`(秒)
    var retryAfter: Int?
    /// 有就拿它当正文,不发 `message`
    var json: Data?

    static let accepted = WebhookResponse(status: 202, message: "已收下")
    static let duplicate = WebhookResponse(status: 200, message: "这次投递之前已收下")
    static let unavailable = WebhookResponse(status: 503, message: "事件日志没收下,稍后重发", retryAfter: retrySeconds)
    static let busy = WebhookResponse(status: 503, message: "同时连接太多,稍后重发", retryAfter: retrySeconds)
    /// 503 叫对方过几秒再来
    static let retrySeconds = 5
    static let continueBody = WebhookResponse(status: 100, message: "")

    var reason: String {
        switch status {
        case 100: "Continue"
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 411: "Length Required"
        case 413: "Content Too Large"
        case 421: "Misdirected Request"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        default: "Service Unavailable"
        }
    }

    /// 写回连接的字节
    var bytes: Data {
        if status == 100 { return Data("HTTP/1.1 100 Continue\r\n\r\n".utf8) }
        let retry = retryAfter.map { "Retry-After: \($0)\r\n" } ?? ""
        guard status != 204 else { return Data("HTTP/1.1 204 \(reason)\r\n\(retry)Connection: close\r\n\r\n".utf8) }
        let body = json ?? Data((message + "\n").utf8)
        let type = json == nil ? "text/plain" : "application/json"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type); charset=utf-8\r\n\(retry)"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

/// 请求头:请求行与头字段(名字小写;同名出现几次都留着,要唯一的字段由读取方判)
struct WebhookHead: Sendable, Equatable {
    let method: String
    let target: String
    let fields: [String: [String]]

    /// 至多出现一次的字段:没有 = nil,重复 = 失败
    func single(_ name: String) -> Result<String?, WebhookResponse> {
        guard let values = fields[name] else { return .success(nil) }
        guard values.count == 1 else { return .failure(WebhookResponse(status: 400, message: "请求头 \(name) 出现了不止一次")) }
        return .success(values[0])
    }
}

/// Webhook 请求的检查(纯函数,不碰网络;WebhookSource 按顺序调):
/// 1. 读到空行为止的请求头不超过 16 KiB,能解析、不含裸 CR / LF 与 HTAB 以外的控制字符(431 / 400);
/// 2. `prepare`:方法是 POST(405)、Host 是 127.0.0.1、localhost 或配置 hosts 里的(可带端口;缺 400,别的 421)、
///    路径是 `/webhook/<名>` 且这个名字配了(404)、不收 chunked(400)、
///    Content-Length 有且唯一且不超过 1 MiB(411 / 400 / 413)、投递号有(400)、
///    签名头有且唯一且是 `sha256=<64 位十六进制>`(401 / 400)——签名头不合格不读正文;
/// 3. 读满正文后 `event`:用这一项的密钥验 HMAC-SHA256(401),过了才产生事件。
/// 不合格的请求不产生事件、不写日志库;提示里不回显密钥与签名。
enum WebhookRequest {
    static let maxHeaderBytes = 16 * 1024
    static let maxBodyBytes = 1024 * 1024
    /// 投递号的长度上限
    static let maxDeliveryIDLength = 128

    /// 头里认的投递号与签名字段(先看 Vela 自己的,再看 GitHub 的)
    static let deliveryFields = ["x-vela-delivery", "x-github-delivery"]
    static let signatureFields = ["x-vela-signature", "x-hub-signature-256"]

    /// 过了正文之前那些检查的请求:该读多少正文、对着哪一项验签
    struct Prepared: Sendable, Equatable {
        let trigger: WebhookTrigger
        let bodyLength: Int
        let deliveryID: String
        /// 签名头解出的 32 字节
        let signature: Data
        /// 对方在等「100 Continue」才发正文(curl 正文大于 1 KiB 时会这样)
        let expectsContinue: Bool
    }

    /// 空行(\r\n\r\n)之后第一个字节的位置;还没读到空行返回 nil
    static func headerEnd(in buffer: Data) -> Int? {
        buffer.firstRange(of: Data("\r\n\r\n".utf8)).map(\.upperBound)
    }

    /// 解析请求行与头字段(不含空行之后的内容)
    static func parseHead(_ data: Data) -> Result<WebhookHead, WebhookResponse> {
        let bad = WebhookResponse(status: 400, message: "请求头读不懂")
        guard let text = String(data: data, encoding: .utf8) else { return .failure(bad) }
        var lines = text.components(separatedBy: "\r\n")
        while lines.last == "" { lines.removeLast() }
        // 按 CRLF 切完还剩的 CR / LF 是裸的;HTAB 以外的控制字符(含 DEL)也不收。
        // C1 控制字符(U+0080–U+009F)不拦:头字段只拿来比对(方法、路径、长度、投递号限可见 ASCII、签名限十六进制),不进事件
        let control = lines.contains { line in
            line.unicodeScalars.contains { ($0.value < 0x20 && $0 != "\t") || $0.value == 0x7F }
        }
        guard !control else { return .failure(WebhookResponse(status: 400, message: "请求头里有控制字符")) }
        guard let requestLine = lines.first else { return .failure(bad) }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return .failure(bad) }
        var fields: [String: [String]] = [:]
        for line in lines.dropFirst() {
            // 折行(以空白开头)与没有冒号的行都不收
            guard let colon = line.firstIndex(of: ":"), let first = line.first, first != " ", first != "\t" else {
                return .failure(bad)
            }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else {
                return .failure(bad)
            }
            fields[name, default: []].append(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        return .success(WebhookHead(method: String(parts[0]), target: String(parts[1]), fields: fields))
    }

    /// 读正文之前的检查
    static func prepare(_ head: WebhookHead, webhooks: [String: WebhookTrigger],
                        hosts: [String] = []) -> Result<Prepared, WebhookResponse> {
        guard head.method == "POST" else { return .failure(WebhookResponse(status: 405, message: "只收 POST")) }
        if let response = hostProblem(head, hosts: hosts) { return .failure(response) }
        let prefix = "/webhook/"
        guard head.target.hasPrefix(prefix), let trigger = webhooks[String(head.target.dropFirst(prefix.count))] else {
            return .failure(WebhookResponse(status: 404, message: "没有这个 webhook"))
        }
        let length: Int
        switch bodyLength(of: head) {
        case .failure(let response): return .failure(response)
        case .success(let value): length = value
        }
        let deliveryID: String
        switch firstOf(deliveryFields, in: head) {
        case .failure(let response): return .failure(response)
        case .success(nil): return .failure(WebhookResponse(status: 400, message: "要带投递号 X-Vela-Delivery(或 X-GitHub-Delivery)"))
        case .success(let value?):
            guard (1...maxDeliveryIDLength).contains(value.count),
                  value.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else {
                return .failure(WebhookResponse(status: 400, message: "投递号要是 1–\(maxDeliveryIDLength) 个可见 ASCII 字符"))
            }
            deliveryID = value
        }
        let signature: Data
        switch firstOf(signatureFields, in: head) {
        case .failure(let response): return .failure(response)
        case .success(nil): return .failure(WebhookResponse(status: 401, message: "要带签名 X-Vela-Signature(或 X-Hub-Signature-256)"))
        case .success(let value?):
            guard let mac = WebhookSignature.parse(value) else { return .failure(WebhookResponse(status: 401, message: "签名不对")) }
            signature = mac
        }
        let expects = head.fields["expect"]?.contains { $0.lowercased() == "100-continue" } ?? false
        return .success(Prepared(trigger: trigger, bodyLength: length, deliveryID: deliveryID, signature: signature,
                                 expectsContinue: expects))
    }

    /// Host 要带,且是本机或 hosts 里的;提示里不回显请求的 Host
    static func hostProblem(_ head: WebhookHead, hosts: [String]) -> WebhookResponse? {
        switch head.single("host") {
        case .failure(let response): response
        case .success(nil): WebhookResponse(status: 400, message: "要带 Host")
        case .success(let host?): isAllowedHost(host, hosts: hosts) ? nil : misdirected
        }
    }

    /// 正文多长:只认有且唯一、不超过 `limit` 的 Content-Length,不收分块
    static func bodyLength(of head: WebhookHead, limit: Int = maxBodyBytes) -> Result<Int, WebhookResponse> {
        if head.fields["transfer-encoding"] != nil {
            return .failure(WebhookResponse(status: 400, message: "不收 Transfer-Encoding,请带 Content-Length"))
        }
        switch head.single("content-length") {
        case .failure(let response): return .failure(response)
        case .success(nil): return .failure(WebhookResponse(status: 411, message: "要带 Content-Length"))
        case .success(let text?):
            guard !text.isEmpty, text.count <= 10, text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text) else {
                return .failure(WebhookResponse(status: 400, message: "Content-Length 写法不对"))
            }
            guard value <= limit else {
                return .failure(WebhookResponse(status: 413, message: "正文超过 \(limit / 1024) KiB"))
            }
            return .success(value)
        }
    }

    /// 读满正文后:验签,过了产生事件。正文是 JSON 就原样放进 payload,不是就当字符串;不放密钥与签名
    static func event(_ prepared: Prepared, body: Data, now: Date) -> Result<SourceEvent, WebhookResponse> {
        // 入口源拿到的都换成了真值(TriggerSources);没换成的是钥匙串读不出来,不验也不放行
        guard case .plain(let secret) = prepared.trigger.key else {
            return .failure(WebhookResponse(status: 503, message: "这个 webhook 的密钥读不出来",
                                            retryAfter: WebhookResponse.retrySeconds))
        }
        guard WebhookSignature.isValid(prepared.signature, body: body, secret: secret) else {
            return .failure(WebhookResponse(status: 401, message: "签名不对"))
        }
        if let response = JSONDepth.refusal(for: body) { return .failure(response) }
        let trigger = prepared.trigger
        let payload = (try? JSONDecoder().decode(JSON.self, from: body)) ?? .string(String(decoding: body, as: UTF8.self))
        return .success(SourceEvent(
            id: "\(trigger.name)/\(prepared.deliveryID)", type: trigger.eventType, summary: trigger.title ?? trigger.name,
            body: .object([
                "name": .string(trigger.name),
                "instruction": .string(trigger.instruction),
                "payload": payload,
            ]),
            occurredAt: now.timeIntervalSince1970))
    }

    /// Host 认 127.0.0.1、localhost,和入口配置 hosts 里列的域名(隧道用;大小写不敏感、精确匹配、不支持通配)。
    /// 都可带 :端口:请求里的端口不论;hosts 里某项写了端口,就只认那个端口(两边按数字比,1–65535)。
    /// 含非 ASCII 的一律不认(先判,再转小写比:避免大小写折叠把别的字符折成 ASCII)。
    /// DNS 重绑定的网页会带自己的域名,不在清单里就在这里挡掉
    static func isAllowedHost(_ value: String, hosts: [String]) -> Bool {
        guard value.allSatisfy(\.isASCII), let (host, port) = splitHost(value.lowercased()) else { return false }
        if host == "127.0.0.1" || host == "localhost" { return true }
        return hosts.contains { entry in
            guard let (allowedHost, allowedPort) = splitHost(entry.lowercased()) else { return false }
            return allowedHost == host && (allowedPort == nil || allowedPort == port)
        }
    }

    /// 「主机[:端口]」拆开;端口是 1–5 位数字、值在 1–65535,写了冒号就得有端口
    static func splitHost(_ value: String) -> (host: String, port: Int?)? {
        guard let colon = value.lastIndex(of: ":") else { return (value, nil) }
        let digits = value[value.index(after: colon)...]
        guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(digits), (1...65535).contains(port) else { return nil }
        return (String(value[..<colon]), port)
    }

    static let misdirected = WebhookResponse(
        status: 421, message: "Host 不是本机:隧道请把 Host 改写成 localhost,或把这个域名加进 triggers.json 的 hosts")

    /// 几个同义字段里取第一个出现的;同一个字段出现多次算错
    private static func firstOf(_ names: [String], in head: WebhookHead) -> Result<String?, WebhookResponse> {
        for name in names {
            switch head.single(name) {
            case .failure(let response): return .failure(response)
            case .success(let value?): return .success(value)
            case .success(nil): continue
            }
        }
        return .success(nil)
    }
}
