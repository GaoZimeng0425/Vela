import Foundation

/// 接口地址为什么不收(给用户看的一句话)
public enum ModelEndpointProblem: Error, Sendable, Equatable, CustomStringConvertible {
    case unreadable
    case scheme
    case emptyHost
    case host
    case credentials
    case fragment
    case port
    case plainHTTP

    public var description: String {
        switch self {
        case .unreadable: return "地址里有空格或认不出的写法"
        case .scheme: return "地址要以 https:// 开头(本机服务可以用 http://)"
        case .emptyHost: return "地址里没有主机名"
        case .host: return "主机名里有不支持的字符"
        case .credentials: return "地址里不能带用户名或密码,key 在下面单独填"
        case .fragment: return "地址里不能带 #"
        case .port: return "端口要在 1 – 65535 之间"
        case .plainHTTP: return "http 只许本机(localhost、127.0.0.1、::1),别的主机要用 https"
        }
    }
}

/// 一个模型接口的地址:从用户输入的文字解析出请求 URL、来源与是不是智谱。
/// key 按来源(`origin`)存取,换了主机不会把旧 key 发过去
public struct ModelEndpoint: Sendable, Equatable {
    /// 实际发请求的地址(带 /chat/completions)
    public let requestURL: URL
    /// scheme://host[:port],小写,默认端口不写
    public let origin: String
    /// 智谱的主机:只有它收得下智谱专有的请求参数
    public let isGLM: Bool

    /// 默认接口地址(智谱)的基址写法
    public static let defaultText = "https://open.bigmodel.cn/api/paas/v4"

    public static let `default`: ModelEndpoint = {
        guard case .success(let endpoint) = parse(defaultText) else { preconditionFailure("默认接口地址解析不了") }
        return endpoint
    }()

    private static let completionsPath = "/chat/completions"
    private static let defaultPorts = ["http": 80, "https": 443]
    private static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]
    private static let glmDomains = ["bigmodel.cn", "z.ai"]
    private static let hostCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789-._:")

    /// 接受基址(…/v1、…/api/paas/v4)或完整的 …/chat/completions
    public static func parse(_ input: String) -> Result<ModelEndpoint, ModelEndpointProblem> {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let banned = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !text.unicodeScalars.contains(where: banned.contains),
              var components = URLComponents(string: text) else { return .failure(.unreadable) }
        guard let scheme = components.scheme?.lowercased(), defaultPorts[scheme] != nil else { return .failure(.scheme) }
        guard components.user == nil, components.password == nil else { return .failure(.credentials) }
        guard components.fragment == nil else { return .failure(.fragment) }
        let host = (components.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return .failure(.emptyHost) }
        // 百分号转义、非 ASCII 的主机名不收:来源与实际连接的主机必须是同一个写法
        guard host.allSatisfy(hostCharacters.contains), components.encodedHost?.contains("%") != true else {
            return .failure(.host)
        }
        if let port = components.port, !(1...65_535).contains(port) { return .failure(.port) }
        guard scheme == "https" || loopbackHosts.contains(host) else { return .failure(.plainHTTP) }

        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        components.percentEncodedPath = path.hasSuffix(completionsPath) ? path : path + completionsPath
        guard let url = components.url else { return .failure(.unreadable) }

        let bracketed = host.contains(":") ? "[\(host)]" : host
        let port = components.port.flatMap { $0 == defaultPorts[scheme] ? nil : ":\($0)" } ?? ""
        return .success(ModelEndpoint(requestURL: url, origin: "\(scheme)://\(bracketed)\(port)", isGLM: isGLM(host: host)))
    }

    /// 主机本身或它的子域是智谱的域名。按整段域名比,不用包含判断(防 evil-bigmodel.cn、bigmodel.cn.evil.com)
    static func isGLM(host: String?) -> Bool {
        guard var host = host?.lowercased() else { return false }
        if host.hasSuffix(".") { host.removeLast() }
        return glmDomains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
