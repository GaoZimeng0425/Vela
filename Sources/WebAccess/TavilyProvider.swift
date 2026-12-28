import Foundation

extension WebService {
    static let tavily = WebService(
        id: "tavily", name: "Tavily", host: "api.tavily.com", searchSummary: "给 agent 用的搜索,要 key",
        fetchSummary: "提取网页正文,要 key",
        requirement: .requiredKey, homepage: "https://app.tavily.com"
    ) { key, _, transport in
        TavilyProvider(call: WebCall(service: "Tavily", key: key, transport: transport))
    }
}

struct TavilyProvider: WebSearchProvider, WebFetchProvider {
    private static let base = URL(string: "https://api.tavily.com")!

    let call: WebCall
    var serviceID: String { "tavily" }
    var serviceName: String { call.service }

    private struct Search: Decodable {
        struct Item: Decodable {
            let url: String?
            let title: String?
            let content: String?
            let published_date: String?
        }

        let results: [Item]
    }

    private struct Extract: Decodable {
        struct Item: Decodable { let raw_content: String? }
        struct Failure: Decodable { let error: String? }
        let results: [Item]
        let failed_results: [Failure]?
    }

    func search(_ query: String) async throws -> [WebSearchHit] {
        let found = try await post("search", ["query": query, "max_results": webSearchLimit,
                                              "include_published_date": true],
                                   timeout: WebCall.searchTimeout, as: Search.self)
        return Array(found.results.compactMap {
            WebSearchHit.cleaned(title: $0.title, url: $0.url, date: $0.published_date, summary: $0.content)
        }.prefix(webSearchLimit))
    }

    func fetch(_ url: String) async throws -> WebPage {
        let extracted = try await post("extract", ["urls": [url], "format": "markdown"],
                                       timeout: WebCall.fetchTimeout, as: Extract.self)
        return try call.page(title: nil, text: extracted.results.first?.raw_content,
                             unreadable: extracted.failed_results?.first?.error ?? "")
    }

    private func post<T: Decodable>(_ path: String, _ body: [String: Any], timeout: TimeInterval,
                                    as type: T.Type) async throws -> T {
        let request = try call.post(Self.base.appending(path: path), headers: call.bearer, body: body, timeout: timeout)
        return try call.decode(T.self, from: try await call.send(request).body)
    }
}
