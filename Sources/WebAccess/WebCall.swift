import Foundation

/// 各适配器共用的:发请求、按状态码归类、解 JSON、把接口回的原文收拾干净
struct WebCall: Sendable {
    static let searchTimeout: TimeInterval = 30
    static let fetchTimeout: TimeInterval = 60
    private static let messageLimit = 200

    let service: String
    let key: String?
    let transport: any WebTransport
    var unreachableHint: String?

    func failure(_ kind: WebFailure.Kind) -> WebFailure {
        WebFailure(service: service, kind: kind, hint: unreachableHint)
    }

    func post(_ url: URL, headers: [String: String] = [:], body: [String: Any], timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return request
    }

    var bearer: [String: String] {
        key.map { ["Authorization": "Bearer \($0)"] } ?? [:]
    }

    /// 只发,不看状态码
    func exchange(_ request: URLRequest) async throws -> WebResponse {
        do {
            return try await transport.send(request)
        } catch WebTransportError.timeout {
            throw failure(.timeout)
        } catch WebTransportError.tooLarge {
            throw failure(.tooLarge)
        } catch WebTransportError.unreachable(let why) {
            throw failure(.unreachable(clean(why)))
        } catch WebTransportError.insecure {
            throw failure(.unreachable("http 只许本机"))
        }
    }

    /// 发并按状态码归类:2xx 以外一律失败
    func send(_ request: URLRequest) async throws -> WebResponse {
        let response = try await exchange(request)
        try check(response)
        return response
    }

    func check(_ response: WebResponse) throws {
        switch response.status {
        case 200..<300: return
        case 401: throw failure(.badKey(response.status))
        case 403: throw failure(.forbidden(message(in: response.body)))
        case 402, 429, 432, 433: throw failure(.quota(response.status))
        case 300..<400: throw failure(.rejected(response.status, "服务要求跳转,没有跟"))
        default: throw failure(.rejected(response.status, message(in: response.body)))
        }
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw failure(.badResponse)
        }
    }

    /// 错误回应里给人看的那一句:常见的几种写法挨个认,认不出用原文
    private func message(in body: Data) -> String {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let detail = object?["detail"]
        let found = object?["error"] as? String ?? (detail as? [String: Any])?["error"] as? String
            ?? detail as? String ?? object?["message"] as? String
        return clean(found ?? String(decoding: body.prefix(2000), as: UTF8.self))
    }

    /// 接口的原文是外部内容:先抹掉 key,控制与不可见字符换成空格,`⟦` 换掉(拼不出密钥引用),截短
    func clean(_ text: String) -> String {
        let masked = key.map { text.replacingOccurrences(of: $0, with: "***") } ?? text
        let flat = String(String.UnicodeScalarView(masked.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: " "
            default: scalar == "⟦" ? "〔" : scalar
            }
        })).split(separator: " ").joined(separator: " ")
        return flat.count > Self.messageLimit ? String(flat.prefix(Self.messageLimit)) + "…" : flat
    }

    /// `why` 是服务说的原话,没说就给空串
    func page(title: String?, text: String?, unreadable why: @autoclosure () -> String) throws -> WebPage {
        guard let text, !text.isEmpty else { throw failure(.unreadable(clean(why()))) }
        return WebPage(title: title.map { String($0.prefix(WebSearchHit.titleLimit)) }, text: text)
    }
}
