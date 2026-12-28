import Foundation

/// 一家服务的登记:名字、说明、要填什么、去哪申请 key。加一家 = 写一个适配器,在 `all` 里添一行
public struct WebService: Sendable, Identifiable {
    public enum Requirement: Sendable, Equatable {
        /// 不填也能用,填了额度更高
        case optionalKey
        case requiredKey
        /// 只要服务地址(带默认值)
        case address(default: String)
    }

    public typealias Provider = any WebSearchProvider & WebFetchProvider

    public let id: String
    public let name: String
    /// 请求发到哪(设置页显示;RustXNG 以填的地址为准)
    public let host: String
    public let summary: String
    public let requirement: Requirement
    /// 申请 key 或看怎么装的页面
    public let homepage: URL?
    private let build: @Sendable (_ key: String?, _ address: String?, _ transport: any WebTransport) -> Provider?

    init(id: String, name: String, host: String, summary: String, requirement: Requirement, homepage: String,
         build: @escaping @Sendable (String?, String?, any WebTransport) -> Provider?) {
        self.id = id
        self.name = name
        self.host = host
        self.summary = summary
        self.requirement = requirement
        self.homepage = URL(string: homepage)
        self.build = build
    }

    /// 缺该填的东西时是 nil。只看填没填,不发请求去试
    public func provider(key: String?, address: String?, transport: any WebTransport) -> Provider? {
        let key = key.flatMap { $0.isEmpty ? nil : $0 }
        if requirement == .requiredKey, key == nil { return nil }
        return build(key, address, transport)
    }

    public static let all: [WebService] = [.parallel, .firecrawl, .exa, .tavily, .rustxng]

    public static func named(_ id: String) -> WebService? {
        all.first { $0.id == id }
    }
}
