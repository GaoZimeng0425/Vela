import Foundation

/// 一场会话里出现过的网址(ADR-0048 第 8 条)。比对忽略协议、`#` 之后与结尾的斜杠;
/// 出现过的网址的上级路径(不带参数)也算,因为没有多带东西
public struct SeenWebAddresses: Sendable {
    private var addresses: [WebAddress] = []

    public init() {}

    /// web_fetch 读成了:它自己那个网址算出现过(已经读过,再读不多带东西);
    /// 结果里嵌在它路径、参数里的另一个网址(原样或接长了)不算
    public mutating func addFetch(of address: WebAddress, result: String) {
        addresses.append(address)
        add(result, excluding: address.tail)
    }

    /// 记下这段文字里的网址(带协议的与裸域名写法)。`excluding` 是这次调用自己带去的文字:
    /// 里面带着的网址(含编码、嵌着的),原样或接长了再出现都不记——那是模型拼的
    public mutating func add(_ text: String, excluding: String = "") {
        let echoed = excluding.isEmpty ? [] : Self.carried(in: excluding)
        addresses += Self.addresses(in: text).filter { found in
            echoed.isEmpty || !echoed.contains(where: found.canonical.hasPrefix)
        }
    }

    /// 参数里带着的网址:逐层解码,每层再从嵌着的协议头、参数值、路径各段往后认。只有主机的不算
    private static func carried(in argument: String) -> [String] {
        let pieces = WebText.layers(argument).flatMap { layer -> [Substring] in
            var starts = [layer.startIndex]
            var rest = layer.startIndex
            while let scheme = layer.range(of: "https?://", options: [.regularExpression, .caseInsensitive],
                                           range: rest..<layer.endIndex) {
                starts.append(scheme.lowerBound)
                rest = scheme.upperBound
            }
            starts += layer.indices.filter { "/=&?#".contains(layer[$0]) }.map { layer.index(after: $0) }
            return starts.prefix(pieceLimit).map { layer[$0...].prefix(WebAddress.maxLength) }
        }
        return Set(pieces).flatMap { addresses(in: String($0)) }.filter { !$0.isBare }.map(\.canonical)
    }

    /// 一层里至多从这么多处往后认
    private static let pieceLimit = 100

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
            return variants(of: String(text[found])).compactMap { candidate in
                let full = candidate.lowercased().hasPrefix("http") && candidate.contains("://")
                    ? candidate : "https://" + candidate
                return try? WebAddress.check(full).get()
            }
        }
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
