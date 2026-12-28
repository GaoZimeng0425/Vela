import Foundation

/// 一场会话里出现过的网址(ADR-0048 第 8 条)。比对忽略协议、`#` 之后与结尾的斜杠;
/// 出现过的网址的上级路径(不带参数)也算,因为没有多带东西
public struct SeenWebAddresses: Sendable {
    private var addresses: [WebAddress] = []

    public init() {}

    /// web_fetch 读成了:它自己那个网址算出现过(已经读过,再读不多带东西)。路径、参数里出现过的主机,
    /// 结果里同一个域(最后两段)的网址一律不记:数据能藏在主机名里,网站回显一下就出去了。
    /// 和正在读的网址主机完全相同的照记
    public mutating func addFetch(of address: WebAddress, result: String) {
        let sites = Set(Self.mentioned(in: address.tail).hosts.map(Self.site))
        addresses.append(address)
        addresses += Self.addresses(in: result).filter { $0.host == address.host || !sites.contains(Self.site($0.host)) }
    }

    /// 记下这段文字里的网址(带协议的与裸域名写法)。`excluding` 是模型拼的搜索词:里面带路径或参数的网址
    /// (含编码、嵌着的)原样或接长了再出现都不记;只提到主机的,不记同一个域的「只有主机」写法。搜索词超过上限的(web_search 现在直接拒,旧日志里可能有),结果整个不记
    public mutating func add(_ text: String, excluding: String = "") {
        guard excluding.count <= WebAddress.maxLength else { return }
        let mentioned = excluding.isEmpty ? Mentioned(hosts: [], addresses: []) : Self.mentioned(in: excluding)
        let sites = Set(mentioned.hosts.map(Self.site))
        let deep = Set(mentioned.addresses.filter { !$0.isBare }.map(\.canonical))
        addresses += Self.addresses(in: text).filter { found in
            !(found.isBare && sites.contains(Self.site(found.host))) && !deep.contains(where: found.canonical.hasPrefix)
        }
    }

    /// 主机的最后两段。按整个主机比有缝:回显时加个转义,认出来的就是另一个主机。
    /// co.uk、github.io 这类会多排除一些,只是多问
    private static func site(_ host: String) -> String {
        host.split(separator: ".").suffix(2).joined(separator: ".")
    }

    /// 参数里写到的主机与网址
    private struct Mentioned {
        let hosts: [String]
        let addresses: [WebAddress]
    }

    /// 逐层解码,每层都找。主机在整段上认,多长都不截;网址从每个主机、协议头起往后认一条(嵌着的也认得到),
    /// 每条最多看一个网址那么长,所以耗时与长度成线性。同样的串只查一次
    private static func mentioned(in argument: String) -> Mentioned {
        var hosts: Set<String> = []
        var urls: Set<String> = []
        for layer in WebText.layers(argument) {
            let whole = NSRange(layer.startIndex..., in: layer)
            var starts: Set<Int> = []
            for match in hostPatterns.flatMap({ $0.matches(in: layer, range: whole) }) {
                guard let range = Range(match.range, in: layer) else { continue }
                hosts.insert(String(layer[range]))
                starts.insert(match.range.location)
            }
            for start in starts {
                let reach = NSRange(location: start, length: min(whole.length - start, WebAddress.maxLength + 1))
                if let url = pattern.firstMatch(in: layer, options: [.anchored, .withTransparentBounds], range: reach),
                   let range = Range(url.range, in: layer) {
                    urls.insert(String(layer[range]))
                }
            }
        }
        let found = urls.flatMap(ends(of:)).compactMap(address(written:))
        let named = hosts.flatMap(ends(of:)).compactMap(address(written:))
        return Mentioned(hosts: (named + found).map(\.host), addresses: found)
    }

    /// 协议头带着的主机部分;不带协议的域名(中文域名单认一遍,免得粘着的中文盖掉英文域名)
    private static let hostPatterns = [
        #"(?i)https?://[^\s<>"'`\\/?#\x{3001}\x{3002}\x{FF0C}]+"#,
        #"(?i)(?<![a-z0-9_.-])(?:[a-z0-9_-]{1,63}\.){1,32}(?:xn--[a-z0-9-]{2,59}|[a-z]{2,63})"#,
        #"(?<![\p{L}\p{N}_.-])(?:[\p{L}\p{N}_-]{1,63}\.){1,32}\p{L}{2,63}"#,
    ].map(regex)

    // 写死的式子,编不过属于程序错误
    private static func regex(_ source: String) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: source)
    }

    public func covers(_ asked: WebAddress) -> Bool {
        addresses.contains { seen in
            guard seen.host == asked.host, seen.port == asked.port else { return false }
            if asked.query == seen.query, asked.segments == seen.segments { return true }
            return asked.query == nil && seen.segments.starts(with: asked.segments)
        }
    }

    /// 带协议的整段到空白或中文标点为止;不带协议的只认英文域名
    // 写死的式子,编不过属于程序错误
    // swiftlint:disable:next force_try
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?i)https?://[^\s<>"'`\\\x{3001}\x{3002}\x{FF0C}\x{FF1B}\x{FF1A}\x{FF01}\x{FF1F}\x{FF08}\x{FF09}【】「」『』《》]+|(?<![a-z0-9_.-])(?:[a-z0-9_-]{1,63}\.){1,32}[a-z]{2,63}(?::\d{1,5})?(?:[/?#][a-z0-9\-._~:/?#\[\]@!$&()*+,;=%]*)?"#)

    private static let trailing: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "*", "_", "~", "|"]

    private static let trailingLimit = 32

    static func addresses(in text: String) -> [WebAddress] {
        let range = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: range).flatMap { match -> [WebAddress] in
            guard let found = Range(match.range, in: text) else { return [] }
            return variants(of: String(text[found])).compactMap(address(written:))
        }
    }

    private static func address(written candidate: String) -> WebAddress? {
        let full = candidate.lowercased().hasPrefix("http") && candidate.contains("://")
            ? candidate : "https://" + candidate
        return try? WebAddress.check(full).get()
    }

    /// 参数里认出的串:结尾标点只分「原样」与「一次削净」(排除按前缀比,削净的那个盖得住中间的),
    /// 不像结果里那样一个个削——重复的串后面跟一串点会很慢
    private static func ends(of found: String) -> Set<String> {
        var result: Set<String> = []
        for candidate in [found, String(found.prefix(while: \.isASCII))] where candidate.count <= WebAddress.maxLength {
            result.insert(candidate)
            var end = candidate[...]
            while let last = end.last, trailing.contains(last) { end = end.dropLast() }
            result.insert(String(end))
        }
        return result
    }

    /// 网址后面常粘着标点与中文:原样、到第一个非英文字符为止,两种各再一个个去掉结尾的标点
    private static func variants(of found: String) -> Set<String> {
        var result: Set<String> = []
        // 超长的先丢,不去一个个削结尾;削也有上限
        for var candidate in [found, String(found.prefix(while: \.isASCII))] where candidate.count <= WebAddress.maxLength {
            result.insert(candidate)
            for _ in 0..<trailingLimit {
                guard let last = candidate.last, trailing.contains(last) else { break }
                candidate.removeLast()
                result.insert(candidate)
            }
        }
        return result
    }
}
