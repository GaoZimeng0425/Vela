import Foundation

extension WebService {
    static let exa = WebService(
        id: "exa", name: "Exa", host: "api.exa.ai", searchSummary: "按语义找网页,要 key",
        fetchSummary: "取网页正文,要 key",
        requirement: .requiredKey, homepage: "https://dashboard.exa.ai/api-keys"
    ) { key, _, transport in
        ExaProvider(call: WebCall(service: "Exa", key: key, transport: transport))
    }
}

struct ExaProvider: WebSearchProvider, WebFetchProvider {
    private static let base = URL(string: "https://api.exa.ai")!

    let call: WebCall
    var serviceID: String { "exa" }
    var serviceName: String { call.service }

    private var headers: [String: String] {
        call.key.map { ["x-api-key": $0] } ?? [:]
    }

    private struct Response: Decodable {
        struct Item: Decodable {
            let url: String?
            let title: String?
            let publishedDate: String?
            let highlights: [String]?
            let text: String?
        }

        struct Status: Decodable {
            struct Failure: Decodable {
                let tag: String?
                let httpStatusCode: Int?
            }

            let error: Failure?
        }

        let results: [Item]
        /// 读网页时逐个网址的成败:200 里也可能全是失败
        let statuses: [Status]?
    }

    func search(_ query: String) async throws -> [WebSearchHit] {
        let body: [String: Any] = ["query": query, "type": "auto", "numResults": webSearchLimit,
                                   "contents": ["highlights": true]]
        return Array(try await post("search", body, timeout: WebCall.searchTimeout).results.compactMap {
            WebSearchHit.cleaned(title: $0.title, url: $0.url, date: $0.publishedDate,
                                 summary: $0.highlights?.joined(separator: "\n"))
        }.prefix(webSearchLimit))
    }

    func fetch(_ url: String) async throws -> WebPage {
        let response = try await post("contents", ["urls": [url], "text": ["linkStyle": "full"]], timeout: WebCall.fetchTimeout)
        let why = response.statuses?.compactMap(\.error).first.map { error in
            [error.tag, error.httpStatusCode.map(String.init)].compactMap(\.self).joined(separator: " ")
        }
        return try call.page(title: response.results.first?.title, text: response.results.first?.text,
                             unreadable: why ?? "")
    }

    private func post(_ path: String, _ body: [String: Any], timeout: TimeInterval) async throws -> Response {
        let request = try call.post(Self.base.appending(path: path), headers: headers, body: body, timeout: timeout)
        return try call.decode(Response.self, from: try await call.send(request).body)
    }
}
