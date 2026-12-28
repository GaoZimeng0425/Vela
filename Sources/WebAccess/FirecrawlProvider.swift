import Foundation

extension WebService {
    static let firecrawl = WebService(
        id: "firecrawl", name: "Firecrawl", host: "api.firecrawl.dev", searchSummary: "不填 key 按 IP 限量,填了额度更高",
        fetchSummary: "回网页正文(Markdown);不填 key 按 IP 限量",
        requirement: .optionalKey, homepage: "https://www.firecrawl.dev/app/api-keys"
    ) { key, _, transport in
        FirecrawlProvider(call: WebCall(service: "Firecrawl", key: key, transport: transport))
    }
}

struct FirecrawlProvider: WebSearchProvider, WebFetchProvider {
    private static let base = URL(string: "https://api.firecrawl.dev/v2")!

    let call: WebCall
    var serviceID: String { "firecrawl" }
    var serviceName: String { call.service }

    private struct Search: Decodable {
        struct Data: Decodable {
            struct Item: Decodable {
                let url: String?
                let title: String?
                let description: String?
            }

            let web: [Item]?
        }

        let success: Bool
        let data: Data?
        let error: String?
    }

    private struct Scrape: Decodable {
        struct Data: Decodable {
            struct Metadata: Decodable {
                /// 页面有几个标题标签时回的是数组
                struct Title: Decodable {
                    let first: String?

                    init(from decoder: any Decoder) throws {
                        let box = try decoder.singleValueContainer()
                        first = try (try? box.decode(String.self)) ?? box.decode([String].self).first
                    }
                }

                let title: Title?
                /// 目标网页回的状态码
                let statusCode: Int?
            }

            let markdown: String?
            let metadata: Metadata?
        }

        let success: Bool
        let data: Data?
        let error: String?
    }

    func search(_ query: String) async throws -> [WebSearchHit] {
        let request = try call.post(Self.base.appending(path: "search"), headers: call.bearer,
                                    body: ["query": query, "limit": webSearchLimit], timeout: WebCall.searchTimeout)
        let response = try await call.send(request)
        let found = try call.decode(Search.self, from: response.body)
        guard found.success else { throw call.failure(.rejected(response.status, call.clean(found.error ?? ""))) }
        return Array((found.data?.web ?? []).compactMap {
            WebSearchHit.cleaned(title: $0.title, url: $0.url, date: nil, summary: $0.description)
        }.prefix(webSearchLimit))
    }

    func fetch(_ url: String) async throws -> WebPage {
        let body: [String: Any] = ["url": url, "formats": ["markdown"], "onlyMainContent": true]
        let request = try call.post(Self.base.appending(path: "scrape"), headers: call.bearer, body: body,
                                    timeout: WebCall.fetchTimeout)
        let scraped = try call.decode(Scrape.self, from: try await call.send(request).body)
        let metadata = scraped.data?.metadata
        if let status = metadata?.statusCode, status >= 400 { throw call.failure(.unreadable("HTTP \(status)")) }
        return try call.page(title: metadata?.title?.first, text: scraped.success ? scraped.data?.markdown : nil,
                             unreadable: scraped.error ?? "")
    }
}
