import Foundation

extension WebService {
    static let parallel = WebService(
        id: "parallel", name: "Parallel", host: "mcp.parallel.ai", searchSummary: "不填 key 也能用,填了额度更高",
        fetchSummary: "不填 key 也能用;能过多数反爬验证",
        requirement: .optionalKey, homepage: "https://platform.parallel.ai"
    ) { key, _, transport in
        ParallelProvider(call: WebCall(service: "Parallel", key: key, transport: transport))
    }
}

/// 走它的 MCP 地址:不用 key、一次请求就能调,不用握手(ADR-0048)
struct ParallelProvider: WebSearchProvider, WebFetchProvider {
    private static let endpoint = URL(string: "https://mcp.parallel.ai/mcp")!

    let call: WebCall
    var serviceID: String { "parallel" }
    var serviceName: String { call.service }

    private struct Envelope<Content: Decodable>: Decodable {
        struct Result: Decodable {
            struct Block: Decodable { let text: String? }
            let isError: Bool?
            let structuredContent: Content?
            let content: [Block]?
        }

        struct RPCError: Decodable { let message: String? }
        let result: Result?
        let error: RPCError?
    }

    private struct Search: Decodable {
        struct Item: Decodable {
            let url: String?
            let title: String?
            let publish_date: String?
            let excerpts: [String]?
        }

        let results: [Item]
    }

    private struct Fetched: Decodable {
        struct Item: Decodable {
            let title: String?
            let full_content: String?
            let excerpts: [String]?
        }

        struct Failure: Decodable {
            let error_type: String?
            let http_status_code: Int?
        }

        let results: [Item]
        let errors: [Failure]?
    }

    func search(_ query: String) async throws -> [WebSearchHit] {
        let found = try await tool("web_search", ["objective": query, "search_queries": [query]],
                                   timeout: WebCall.searchTimeout, as: Search.self)
        return Array(found.results.compactMap {
            WebSearchHit.cleaned(title: $0.title, url: $0.url, date: $0.publish_date,
                                 summary: $0.excerpts?.joined(separator: "\n"))
        }.prefix(webSearchLimit))
    }

    func fetch(_ url: String) async throws -> WebPage {
        let fetched = try await tool("web_fetch", ["urls": [url], "full_content": true],
                                     timeout: WebCall.fetchTimeout, as: Fetched.self)
        let first = fetched.results.first
        let text = first?.full_content ?? first?.excerpts?.joined(separator: "\n\n")
        let why = fetched.errors?.first.map { error in
            [error.error_type, error.http_status_code.map(String.init)].compactMap(\.self).joined(separator: " ")
        }
        return try call.page(title: first?.title, text: text, unreadable: why ?? "")
    }

    private func tool<T: Decodable>(_ name: String, _ arguments: [String: Any], timeout: TimeInterval,
                                    as type: T.Type) async throws -> T {
        var headers = call.bearer
        headers["Accept"] = "application/json, text/event-stream"
        let body: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                   "params": ["name": name, "arguments": arguments]]
        let response = try await call.send(try call.post(Self.endpoint, headers: headers, body: body, timeout: timeout))
        let envelope = try call.decode(Envelope<T>.self, from: try message(in: response.body))
        if let error = envelope.error { throw call.failure(.rejected(response.status, call.clean(error.message ?? ""))) }
        guard let result = envelope.result else { throw call.failure(.badResponse) }
        let text = result.content?.compactMap(\.text).joined(separator: "\n") ?? ""
        if result.isError == true { throw call.failure(.rejected(response.status, call.clean(text))) }
        if let content = result.structuredContent { return content }
        return try call.decode(T.self, from: Data(text.utf8))
    }

    /// 回的可能是 SSE(`data: {…}`)或直接一个 JSON;SSE 取带结果的那一条
    private func message(in body: Data) throws -> Data {
        if body.first == UInt8(ascii: "{") { return body }
        let found = Self.events(in: body).last { data in
            let text = String(decoding: data, as: UTF8.self)
            return text.contains("\"result\"") || text.contains("\"error\"")
        }
        guard let found else { throw call.failure(.badResponse) }
        return found
    }

    /// SSE 按字节只认 `\n` 切行(去掉结尾的 `\r`):U+2028 这些是正文里的字,不是换行。
    /// 空行分开各个 event,一个 event 的几行 `data:` 用 `\n` 拼起来
    private static func events(in body: Data) -> [Data] {
        let prefix = Data("data:".utf8)
        var events: [Data] = []
        var pending: [Data] = []
        for var line in body.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) + [Data()] {
            if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
            if line.starts(with: prefix) {
                pending.append(Data(line.dropFirst(prefix.count)))
            } else if line.isEmpty, !pending.isEmpty {
                events.append(Data(pending.joined(separator: Data("\n".utf8))))
                pending = []
            }
        }
        return events
    }
}
