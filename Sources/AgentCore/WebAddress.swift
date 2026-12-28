import Foundation

/// 要读的网址:门控(问不问)与 web_fetch(发什么)共用一套检查与写法(ADR-0048 第 8、9 条),同 ImageFilePath。
/// 只看写法,不解析域名
public struct WebAddress: Sendable, Equatable {
    public struct Refusal: Error, Equatable {
        public let reason: String
    }

    public static let maxLength = 2000

    /// 发给服务的写法:协议与主机小写,主机去掉结尾的点,`#` 之后的不带(它也能夹带数据)
    public let sent: String
    /// 主机(IPv6 不带方括号)
    public let host: String
    let port: Int?
    /// 路径按段,结尾的斜杠不算
    let segments: [Substring]
    let query: String?

    public static func check(_ raw: String?) -> Result<WebAddress, Refusal> {
        let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return refuse("缺少网址 url") }
        guard text.count <= maxLength else { return refuse("网址超过 \(maxLength) 字") }
        guard !text.unicodeScalars.contains(where: isBanned) else { return refuse("网址里有空白、反斜杠或看不见的字符") }
        let decoded = text.removingPercentEncoding ?? text
        guard !text.contains("⟦secret:"), !decoded.contains("⟦secret:") else { return refuse("网址里带着密钥引用,不能发给外面") }
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return refuse("只读 http 与 https 的网址") }
        guard parts.user == nil, parts.password == nil else { return refuse("网址不能带用户名密码") }
        guard !authority(of: text).contains("%"), let written = parts.host, !written.isEmpty else {
            return refuse("网址里没有像样的主机名")
        }
        // 全角数字、中文句号这些,有的解析器当成半角;按它们认得的样子判
        let folded = written.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: "。", with: ".")
        let candidate = folded.allSatisfy(\.isASCII) ? folded : (parts.encodedHost ?? folded)
        switch WebHost.check(candidate) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let host):
            parts.scheme = scheme
            parts.encodedHost = host.contains(":") ? "[\(host)]" : host
            parts.fragment = nil
            guard let sent = parts.string else { return refuse("网址写法看不懂") }
            var segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
                .map { Substring(upperEscapes($0)) }
            while segments.last?.isEmpty == true { segments.removeLast() }
            if segments.first?.isEmpty == true { segments.removeFirst() }
            let query = parts.percentEncodedQuery.map { upperEscapes(Substring($0)) }
            let port = parts.port.flatMap { $0 == 80 || $0 == 443 ? nil : $0 }
            return .success(WebAddress(sent: sent, host: host, port: port, segments: segments,
                                       query: query?.isEmpty == true ? nil : query))
        }
    }

    private static func refuse(_ reason: String) -> Result<WebAddress, Refusal> {
        .failure(Refusal(reason: reason))
    }

    private static func isBanned(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\\" || scalar.properties.isWhitespace || scalar.properties.isDefaultIgnorableCodePoint { return true }
        switch scalar.properties.generalCategory {
        case .control, .format: return true
        default: return false
        }
    }

    /// `://` 之后、第一个 `/?#` 之前
    private static func authority(of text: String) -> Substring {
        guard let start = text.range(of: "://")?.upperBound else { return "" }
        return text[start...].prefix { !"/?#".contains($0) }
    }

    /// `%e4` 与 `%E4` 是同一个字节
    private static func upperEscapes(_ text: Substring) -> String {
        var result = ""
        var pending = 0
        for character in text {
            result += pending > 0 ? character.uppercased() : String(character)
            pending = character == "%" ? 2 : max(0, pending - 1)
        }
        return result
    }
}
