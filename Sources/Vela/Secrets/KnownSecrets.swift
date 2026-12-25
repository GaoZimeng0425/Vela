import Foundation
import Memory
import SecretVault

/// 这次启动见过的密钥,与它们的引用。规则靠键名和前缀认密钥;命令把它 `echo` 出来、输入框里显示着它时没有这些,
/// 就靠这里按原样找。只找像密钥的值——`POSTGRES_PASSWORD=postgres` 之后,正文里的 postgres 还是那个词。
struct KnownSecrets {
    /// 短于这么多字的不全文找
    private static let bareMinimum = 8
    /// 短于这么多字、又只有小写字母数字的(`api2token`),挨着字母、数字、下划线就算是别的词的一部分(键名、标识符)。
    /// 有大写或符号的不看左右:`mysql -pTr0ub4dor-3x` 里它就紧贴着 `-p`
    private static let standaloneBelow = 16
    /// 截短的密钥至少剩这么多字才认
    private static let fragmentMinimum = 20
    /// 最多记着这么多条去全文找:条条都找会越来越慢。满了先忘掉成批冒出来的(日志里的令牌),再忘最久没用的
    private static let bareLimit = 200

    /// 一条要全文找的密钥
    private struct Entry {
        let value: String
        /// 原样,与写进 JSON 之后的样子(`/`、引号、反斜杠前面多一个反斜杠)
        let forms: [String]
        let mark: String
        let bulk: Bool
    }

    private var refs: [String: SecretRef] = [:]
    /// 按用到的先后,最近的在后
    private var entries: [Entry] = []
    /// 要找的写法,长的在前(短的可能是长的一截)
    private var needles: [(text: String, mark: String)] = []
    /// 盯着的:Vela 自己用的密钥(模型 key、配置里的令牌),对话里还没出现过,所以没有引用。
    /// 不先给引用:引用能换回真值,没露过面的号不该解得开
    private(set) var watched: [String] = []
    /// 盯过的不会被忘掉
    private var pinned: Set<String> = []
    /// 又盯上了几条:换过的文本要重算。只增:撤掉一条再盯一条,条数一样,旧的缓存却不能用
    private(set) var watchRevision = 0

    /// 盯着的条数
    var watchCount: Int { pinned.count }

    func unwatching(_ value: String) -> KnownSecrets {
        guard pinned.contains(value) else { return self }
        var next = self
        next.pinned.remove(value)
        next.watched.removeAll { $0 == value }
        return next
    }

    subscript(value: String) -> SecretRef? { refs[value] }

    /// 盯上一条。不像密钥的(本机服务随便填的 `ollama`)不盯:那是个会在正文里出现的词
    func watching(_ value: String) -> KnownSecrets {
        guard Self.standsOut(value), !pinned.contains(value) else { return self }
        var next = self
        next.pinned.insert(value)
        next.watchRevision += 1
        if refs[value] == nil { next.watched.append(value) }
        return next
    }

    /// 盯着的里面,这段文本里露面了的
    func surfacing(in text: String) -> [String] {
        watched.filter { Self.mentions($0, in: text) }
    }

    /// 记下一条,返回新的一份。`bulk`:与一大批别的一起冒出来的,不像是用户要用的
    func adding(_ value: String, _ ref: SecretRef, bulk: Bool = false) -> KnownSecrets {
        var next = self
        next.refs[value] = ref
        next.watched.removeAll { $0 == value }
        guard Self.standsOut(value) else { return next }
        next.entries.append(Entry(value: value, forms: Self.forms(of: value), mark: ref.text, bulk: bulk))
        if next.entries.count > Self.bareLimit {
            let forgettable = next.entries.indices.filter { !next.pinned.contains(next.entries[$0].value) }
            if let index = forgettable.first(where: { next.entries[$0].bulk }) ?? forgettable.first { next.entries.remove(at: index) }
        }
        next.rebuildNeedles()
        return next
    }

    /// 用过一次的挪到最近:忘也最后忘它。忘了的重新记上
    func using(_ value: String) -> KnownSecrets {
        guard let ref = refs[value], entries.last?.value != value || entries.last?.bulk == true else { return self }
        var next = self
        next.entries.removeAll { $0.value == value }
        return next.adding(value, ref)
    }

    private mutating func rebuildNeedles() {
        needles = entries.flatMap { entry in entry.forms.map { (text: $0, mark: entry.mark) } }.sorted { $0.text.count > $1.text.count }
    }

    /// 文本里有没有这条密钥或它截短剩下的一截
    static func mentions(_ value: String, in text: String) -> Bool {
        forms(of: value).contains { has(form: $0, in: text) }
    }

    /// 规则没认出来的地方再找一遍:整条的换成引用,截短的换成占位符。已经是引用的那几段不碰。
    /// `hidingWatched`:盯着的、还没有引用的换成占位符(写盘、存不进金库时用:那两处给不了引用)
    func replacingBare(in text: String, hidingWatched: Bool = false) -> String {
        let hidden = hidingWatched ? watched.flatMap { value in Self.forms(of: value).map { (text: $0, mark: SecretRedactor.placeholder) } } : []
        let present = (needles + hidden).filter { Self.has(form: $0.text, in: text) }
        guard !present.isEmpty else { return text }
        var result = ""
        var rest = text[...]
        while let mark = rest.firstRange(of: /⟦secret:[0-9]{1,18}⟧/) {
            result += Self.replace(present, in: String(rest[..<mark.lowerBound])) + rest[mark]
            rest = rest[mark.upperBound...]
        }
        return result + Self.replace(present, in: String(rest))
    }

    private static func forms(of value: String) -> [String] {
        guard value.contains(where: { "/\"\\\n\r\t".contains($0) }), let data = try? JSONEncoder().encode(value) else { return [value] }
        let escaped = String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
        let slashesKept = escaped.replacingOccurrences(of: "\\/", with: "/")
        return [value, escaped, slashesKept].reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    private static func has(form: String, in text: String) -> Bool {
        guard form.count > fragmentMinimum else { return has(form, in: text) }
        return has(String(form.prefix(fragmentMinimum)), in: text) || has(String(form.suffix(fragmentMinimum)), in: text)
    }

    /// 按字节找。绝大多数值都不在文本里,先用它筛掉,比逐字比快得多
    private static func has(_ needle: String, in text: String) -> Bool {
        var needle = needle, text = text
        return text.withUTF8 { hay in
            needle.withUTF8 { memmem(hay.baseAddress, hay.count, $0.baseAddress, $0.count) != nil }
        }
    }

    /// 整条的全换完再找截短的:两条密钥开头相同时,先找截短的会把另一条整的咬掉一半。
    /// 正文能被引用切成几千小段,每段都要对一遍名单:这一段里没有的先按字节筛掉
    private static func replace(_ needles: [(text: String, mark: String)], in text: String) -> String {
        guard !text.isEmpty else { return text }
        let whole = needles.reduce(text) { has($1.text, in: $0) ? replaceWhole($1.text, with: $1.mark, in: $0) : $0 }
        return needles.reduce(whole) { has(form: $1.text, in: $0) ? replaceFragments(of: $1.text, in: $0) : $0 }
    }

    /// 值里字母数字都有才像密钥;只带一个数字又没有大写的(`us-east-1`、`parts[1]`)、路径与网址也常是这样,但它们是正常内容
    private static func standsOut(_ value: String) -> Bool {
        value.count >= bareMinimum && !value.hasPrefix("/") && !value.hasPrefix("~") && !value.contains("://")
            && value.contains { $0.isASCII && $0.isLetter } && value.contains { $0.isASCII && $0.isNumber }
            && (value.count { $0.isASCII && $0.isNumber } > 1 || value.contains { $0.isASCII && $0.isUppercase })
    }

    /// 私钥块的头尾是人人都一样的 BEGIN / END 行,拿来认截短的会误伤
    private static func hasDistinctEnds(_ value: String) -> Bool { !value.hasPrefix("-----BEGIN") }

    private static func replaceWhole(_ value: String, with mark: String, in text: String) -> String {
        var result = ""
        var cursor = text.startIndex
        while let found = text.range(of: value, options: .literal, range: cursor..<text.endIndex) {
            let partOfWord = readsAsWord(value)
                && (text[..<found.lowerBound].last.map(isWordCharacter) == true || text[found.upperBound...].first.map(isWordCharacter) == true)
            result += text[cursor..<found.lowerBound] + (partOfWord ? value : mark)
            cursor = found.upperBound
        }
        return result + text[cursor...]
    }

    private static func readsAsWord(_ value: String) -> Bool {
        value.count < standaloneBelow && value.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character == "_" || (character.isASCII && (character.isLetter || character.isNumber))
    }

    static func replaceFragments(of value: String, in text: String) -> String {
        guard value.count > fragmentMinimum, hasDistinctEnds(value) else { return text }
        let head = String(value.prefix(fragmentMinimum))
        let tail = String(value.suffix(fragmentMinimum))
        let headless = replacingEach(head, in: text) { rest, found in
            let length = zip(rest[found.lowerBound...], value).prefix { $0 == $1 }.count
            return found.lowerBound..<rest.index(found.lowerBound, offsetBy: length)
        }
        return replacingEach(tail, in: headless) { rest, found in
            let length = zip(rest[..<found.upperBound].reversed(), value.reversed()).prefix { $0 == $1 }.count
            return rest.index(found.upperBound, offsetBy: -length)..<found.upperBound
        }
    }

    /// 每找到一处 `needle`,把 `extent` 圈出的那段换成占位符。从换到的地方往后接着找,不从头:
    /// 换进去的占位符不含密钥的字,它和它前面的部分不会再配上(密钥里恰好有占位符的字时照旧从头找)
    private static func replacingEach(_ needle: String, in text: String,
                                      extent: (Substring, Range<String.Index>) -> Range<String.Index>) -> String {
        let restart = needle.contains(where: SecretRedactor.placeholder.contains)
        var done = ""
        var rest = text[...]
        while let found = rest.range(of: needle, options: .literal) {
            let replaced = extent(rest, found)
            if restart {
                var whole = String(rest)
                let lower = rest.distance(from: rest.startIndex, to: replaced.lowerBound)
                let start = whole.index(whole.startIndex, offsetBy: lower)
                whole.replaceSubrange(start..<whole.index(start, offsetBy: rest[replaced].count), with: SecretRedactor.placeholder)
                rest = whole[...]
                continue
            }
            done += rest[..<replaced.lowerBound]
            done += SecretRedactor.placeholder
            rest = rest[replaced.upperBound...]
        }
        return done.isEmpty ? String(rest) : done + rest
    }
}
