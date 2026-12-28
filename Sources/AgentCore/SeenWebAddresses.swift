import Foundation

/// 一场会话里出现过的网址(ADR-0048 第 8 条)。比对忽略协议、`#` 之后与结尾的斜杠;
/// 出现过的网址的上级路径(不带参数)也算,因为没有多带东西
public struct SeenWebAddresses: Sendable {
    private var addresses: [WebAddress] = []

    public init() {}

    /// 记下这段文字里的网址(带协议的与裸域名写法)。`excluding` 里也有的不记
    public mutating func add(_ text: String, excluding: String = "") {
        let skipped = excluding.isEmpty ? [] : Self.addresses(in: excluding)
        addresses += Self.addresses(in: text).filter { !skipped.contains($0) }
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
        pattern: #"(?i)https?://[^\s<>"'`\\\x{3001}\x{3002}\x{FF0C}\x{FF1B}\x{FF1A}\x{FF01}\x{FF1F}\x{FF08}\x{FF09}【】「」『』《》]+|(?:[a-z0-9_-]+\.)+[a-z]{2,}(?::\d+)?(?:[/?#][a-z0-9\-._~:/?#\[\]@!$&()*+,;=%]*)?"#)

    private static let trailing: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "*", "_", "~", "|"]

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
        for var candidate in [found, String(found.prefix(while: \.isASCII))] {
            result.insert(candidate)
            while let last = candidate.last, trailing.contains(last) {
                candidate.removeLast()
                result.insert(candidate)
            }
        }
        return result
    }
}
