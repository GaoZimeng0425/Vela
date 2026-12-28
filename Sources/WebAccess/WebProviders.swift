import Foundation

/// 走它的 MCP 地址:不用 key,一次请求就能调
struct Parallel: WebProvider {
    let http: WebHTTP

    func search(_ query: String) async throws -> [WebHit] {
        try await call("web_search", ["objective": query, "search_queries": [query]]).list("results")
            .compactMap { WebHit($0, date: $0["publish_date"], summary: $0["excerpts"]) }
    }

    func fetch(_ url: String) async throws -> WebPage {
        let reply = try await call("web_fetch", ["urls": [url], "full_content": true])
        let page = reply.list("results").first
        return try http.page(page?["title"], page?["full_content"], why: reply.list("errors").first?["error_type"])
    }

    private func call(_ tool: String, _ arguments: JSON) async throws -> JSON {
        let data = try await http.data("https://mcp.parallel.ai/mcp", [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments],
        ])
        // 回的是 SSE(`data: {…}`)或直接一个 JSON
        let line = data.split(separator: UInt8(ascii: "\n")).last { $0.starts(with: Data("data:".utf8)) }
        let reply = try http.parse(line.map { Data($0.dropFirst(5)) } ?? data)
        let result = reply["result"] as? JSON
        let text = result?.list("content").first?["text"] as? String ?? ""
        guard let result, result["isError"] as? Bool != true else {
            throw http.failure((reply["error"] as? JSON)?["message"] as? String ?? text)
        }
        return try result["structuredContent"] as? JSON ?? http.parse(Data(text.utf8))
    }
}

struct Firecrawl: WebProvider {
    let http: WebHTTP

    func search(_ query: String) async throws -> [WebHit] {
        try await call("search", ["query": query, "limit": 10]).list("web")
            .compactMap { WebHit($0, summary: $0["description"]) }
    }

    func fetch(_ url: String) async throws -> WebPage {
        let page = try await call("scrape", ["url": url, "formats": ["markdown"], "onlyMainContent": true])
        let about = page["metadata"] as? JSON
        // 目标网页自己报错时,正文是错误页
        if let status = about?["statusCode"] as? Int, status >= 400 { throw http.failure("这个网页读不到 HTTP \(status)") }
        return try http.page((about?["title"] as? [String])?.first ?? about?["title"], page["markdown"], why: about?["error"])
    }

    /// HTTP 200 也可能是失败
    private func call(_ path: String, _ body: JSON) async throws -> JSON {
        let reply = try await http.json("https://api.firecrawl.dev/v2/\(path)", body)
        guard reply["success"] as? Bool == true, let data = reply["data"] as? JSON else {
            throw http.failure(reply["error"] as? String ?? "请求没成")
        }
        return data
    }
}

struct Exa: WebProvider {
    let http: WebHTTP

    func search(_ query: String) async throws -> [WebHit] {
        try await http.json("https://api.exa.ai/search",
                            ["query": query, "type": "auto", "numResults": 10, "contents": ["highlights": true]])
            .list("results").compactMap { WebHit($0, date: $0["publishedDate"], summary: $0["highlights"]) }
    }

    func fetch(_ url: String) async throws -> WebPage {
        let reply = try await http.json("https://api.exa.ai/contents", ["urls": [url], "text": ["linkStyle": "full"]])
        let page = reply.list("results").first
        return try http.page(page?["title"], page?["text"], why: (reply.list("statuses").first?["error"] as? JSON)?["tag"])
    }
}

struct Tavily: WebProvider {
    let http: WebHTTP

    func search(_ query: String) async throws -> [WebHit] {
        try await http.json("https://api.tavily.com/search",
                            ["query": query, "max_results": 10, "include_published_date": true])
            .list("results").compactMap { WebHit($0, date: $0["published_date"], summary: $0["content"]) }
    }

    func fetch(_ url: String) async throws -> WebPage {
        let reply = try await http.json("https://api.tavily.com/extract", ["urls": [url], "format": "markdown"])
        return try http.page(nil, reply.list("results").first?["raw_content"], why: reply.list("failed_results").first?["error"])
    }
}

/// 用户自己跑的服务,只连它的地址
struct RustXNG: WebProvider {
    let http: WebHTTP
    let address: String

    func search(_ query: String) async throws -> [WebHit] {
        try await get("search", ["q": query, "format": "json", "max_results": "10"]).list("results")
            .compactMap { WebHit($0, date: $0["publishedDate"] ?? $0["published"], summary: $0["content"]) }
    }

    func fetch(_ url: String) async throws -> WebPage {
        let page = try await get("scrape", ["url": url, "formats": "markdown", "max_chars": "0"])
        return try http.page(page["title"], page["markdown"], why: page["error"])
    }

    private func get(_ path: String, _ query: KeyValuePairs<String, String>) async throws -> JSON {
        var parts = URLComponents()
        parts.queryItems = query.map { URLQueryItem(name: $0, value: $1) }
        // URLComponents 不编码加号,服务端会读成空格
        let encoded = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        return try await http.json("\(address)\(address.hasSuffix("/") ? "" : "/")\(path)?\(encoded)")
    }
}
