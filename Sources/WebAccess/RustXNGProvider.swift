import Foundation

extension WebService {
    static let rustxng = WebService(
        id: "rustxng", name: "RustXNG", host: "127.0.0.1:29483", searchSummary: "你自己跑的元搜索(Docker),不用 key;默认来源对中文较弱",
        fetchSummary: "用你自己跑的服务读,不用 key;它配了代理就读不了网页",
        requirement: .address(default: RustXNG.defaultAddress), homepage: "https://github.com/RustXNG/RustXNG"
    ) { _, address, transport in
        RustXNG.baseURL(address ?? RustXNG.defaultAddress).map { base in
            RustXNG(base: base, call: WebCall(service: "RustXNG", key: nil, transport: transport,
                                              unreachableHint: "它可能没在跑"))
        }
    }
}

/// 用户自己跑的服务:Vela 只连它的地址,不管安装启停
struct RustXNG: WebSearchProvider, WebFetchProvider {
    static let defaultAddress = "http://127.0.0.1:29483"

    let base: URL
    let call: WebCall
    var serviceID: String { "rustxng" }
    var serviceName: String { call.service }

    /// 填的地址能不能用:https 任意,http 只许本机;不带账号、参数
    static func baseURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased(),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              scheme == "https" || (scheme == "http" && URLSessionWebTransport.isLoopback(host)) else { return nil }
        return parts.url
    }

    private struct Search: Decodable {
        struct Item: Decodable {
            let url: String?
            let title: String?
            let content: String?
            let publishedDate: String?
            let published: String?
        }

        let results: [Item]
    }

    private struct Scrape: Decodable {
        let status: String?
        let title: String?
        let markdown: String?
        let error: String?
        let error_kind: String?

        var why: String { [error_kind, error].compactMap(\.self).joined(separator: ":") }
    }

    func search(_ query: String) async throws -> [WebSearchHit] {
        let request = try get("search", ["q": query, "format": "json", "max_results": String(webSearchLimit)],
                              timeout: WebCall.searchTimeout)
        let found = try call.decode(Search.self, from: try await call.send(request).body)
        return Array(found.results.compactMap {
            WebSearchHit.cleaned(title: $0.title, url: $0.url, date: $0.publishedDate ?? $0.published, summary: $0.content)
        }.prefix(webSearchLimit))
    }

    func fetch(_ url: String) async throws -> WebPage {
        // max_chars=0:不限字数,分页在工具那边做
        let request = try get("scrape", ["url": url, "formats": "markdown", "max_chars": "0"],
                              timeout: WebCall.fetchTimeout)
        let response = try await call.exchange(request)
        // 读不到是 502 加原因(配了代理时一律拒读),把它的原因如实带出来
        if response.status == 502, let failed = try? JSONDecoder().decode(Scrape.self, from: response.body) {
            throw call.failure(.unreadable(call.clean(failed.why)))
        }
        try call.check(response)
        let scraped = try call.decode(Scrape.self, from: response.body)
        return try call.page(title: scraped.title, text: scraped.status == "ok" ? scraped.markdown : nil,
                             unreadable: scraped.why)
    }

    private func get(_ path: String, _ query: KeyValuePairs<String, String>, timeout: TimeInterval) throws -> URLRequest {
        var parts = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)
        // 自己编码:URLComponents 不编码加号,服务端会读成空格
        let allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
            .union(CharacterSet(charactersIn: "-._~"))
        parts?.percentEncodedQueryItems = query.map { name, value in
            URLQueryItem(name: name, value: value.addingPercentEncoding(withAllowedCharacters: allowed))
        }
        guard let url = parts?.url else { throw call.failure(.badResponse) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}
