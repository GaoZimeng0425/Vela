import Foundation

// 联网的两件事:搜索、读网页(ADR-0048)。每家服务一个适配器,差异都在适配器里

public struct WebHit: Sendable, Equatable {
    public let title: String
    public let url: String
    public let date: String?
    public let summary: String
}

public struct WebPage: Sendable, Equatable {
    public let title: String?
    public let text: String
}

public protocol WebProvider: Sendable {
    func search(_ query: String) async throws -> [WebHit]
    func fetch(_ url: String) async throws -> WebPage
}

/// 搜索与读网页各选一家;原始值是存选择的设置键
public enum WebUse: String, Sendable {
    case search = "vela.web.search"
    case fetch = "vela.web.fetch"
}

/// 加一家 = 写一个适配器,在这里添一项
public enum WebService: String, CaseIterable, Identifiable, Sendable {
    case parallel, firecrawl, exa, tavily, rustxng

    public static let rustxngAddress = "http://127.0.0.1:29483"

    public var id: String { rawValue }
    public var needsKey: Bool { self == .exa || self == .tavily }

    public var name: String {
        switch self {
        case .parallel: "Parallel"
        case .firecrawl: "Firecrawl"
        case .exa: "Exa"
        case .tavily: "Tavily"
        case .rustxng: "RustXNG"
        }
    }

    /// 申请 key 或看怎么装的页面
    public var homepage: String {
        switch self {
        case .parallel: "https://platform.parallel.ai"
        case .firecrawl: "https://www.firecrawl.dev/app/api-keys"
        case .exa: "https://dashboard.exa.ai/api-keys"
        case .tavily: "https://app.tavily.com"
        case .rustxng: "https://github.com/RustXNG/RustXNG"
        }
    }

    /// 缺必填的 key 时是 nil
    public func provider(key: String?, address: String, send: @escaping WebSend = webSend) -> (any WebProvider)? {
        if needsKey, key == nil { return nil }
        let bearer = key.map { ["Authorization": "Bearer \($0)"] } ?? [:]
        return switch self {
        case .parallel: Parallel(http: WebHTTP(name: name, headers: bearer, send: send))
        case .firecrawl: Firecrawl(http: WebHTTP(name: name, headers: bearer, send: send))
        case .exa: Exa(http: WebHTTP(name: name, headers: ["x-api-key": key ?? ""], send: send))
        case .tavily: Tavily(http: WebHTTP(name: name, headers: bearer, send: send))
        case .rustxng: RustXNG(http: WebHTTP(name: name, headers: [:], send: send), address: address)
        }
    }
}
