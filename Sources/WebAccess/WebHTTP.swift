import Foundation

public typealias WebSend = @Sendable (URLRequest) async throws -> (Data, URLResponse)
public let webSend: WebSend = { try await URLSession.shared.data(for: $0) }

typealias JSON = [String: Any]

/// 失败写明是哪家、什么原因
struct WebFailure: LocalizedError {
    let errorDescription: String?
}

/// 各家共用:发一个请求,回 JSON
struct WebHTTP: Sendable {
    let name: String
    let headers: [String: String]
    let send: WebSend

    /// 给了 `body` 就是 POST
    func data(_ url: String, _ body: JSON? = nil) async throws -> Data {
        guard let url = URL(string: url) else { throw failure("地址不对") }
        var request = URLRequest(url: url, timeoutInterval: 60)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await send(request) } catch { throw failure(error.localizedDescription) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard 200..<300 ~= status else {
            throw failure("HTTP \(status) \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        return data
    }

    func json(_ url: String, _ body: JSON? = nil) async throws -> JSON {
        try parse(try await data(url, body))
    }

    func parse(_ data: Data) throws -> JSON {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? JSON else { throw failure("返回的内容看不懂") }
        return object
    }

    func page(_ title: Any?, _ text: Any?, why: Any?) throws -> WebPage {
        guard let text = text as? String, !text.isEmpty else { throw failure("这个网页读不到 \(why ?? "")") }
        return WebPage(title: title as? String, text: text)
    }

    func failure(_ why: String) -> WebFailure { WebFailure(errorDescription: "\(name):\(why)") }
}

extension JSON {
    func list(_ key: String) -> [JSON] { self[key] as? [JSON] ?? [] }
}

extension WebHit {
    /// 没有网址的不要;摘要最多 800 字
    init?(_ item: JSON, date: Any? = nil, summary: Any?) {
        guard let url = item["url"] as? String else { return nil }
        let text = summary as? String ?? (summary as? [String])?.joined(separator: "\n") ?? ""
        self.init(title: item["title"] as? String ?? "", url: url, date: date as? String, summary: String(text.prefix(800)))
    }
}
