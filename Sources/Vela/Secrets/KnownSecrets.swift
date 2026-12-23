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
    /// 最多记着这么多条去全文找,满了忘掉最早的:一份日志里可能有几千个令牌,条条都找会越来越慢
    private static let bareLimit = 200

    private var refs: [String: SecretRef] = [:]
    /// 要全文找的,按认出来的先后
    private var recent: [String] = []
    /// 同一批,长的在前(短的可能是长的一截)
    private var bare: [String] = []

    subscript(value: String) -> SecretRef? { refs[value] }

    /// 记下一条,返回新的一份
    func adding(_ value: String, _ ref: SecretRef) -> KnownSecrets {
        var next = self
        next.refs[value] = ref
        if Self.standsOut(value) {
            next.recent = (recent + [value]).suffix(Self.bareLimit)
            next.bare = next.recent.sorted { $0.count > $1.count }
        }
        return next
    }

    /// 文本里有没有这条密钥或它截短剩下的一截
    static func mentions(_ value: String, in text: String) -> Bool {
        guard value.count > fragmentMinimum else { return has(value, in: text) }
        return has(String(value.prefix(fragmentMinimum)), in: text) || has(String(value.suffix(fragmentMinimum)), in: text)
    }

    /// 按字节找。绝大多数值都不在文本里,先用它筛掉,比逐字比快得多
    private static func has(_ needle: String, in text: String) -> Bool {
        var needle = needle, text = text
        return text.withUTF8 { hay in
            needle.withUTF8 { memmem(hay.baseAddress, hay.count, $0.baseAddress, $0.count) != nil }
        }
    }

    /// 规则没认出来的地方再找一遍:整条的换成引用,截短的换成占位符。已经是引用的那几段不碰
    func replacingBare(in text: String) -> String {
        guard !bare.isEmpty else { return text }
        var result = ""
        var rest = text[...]
        while let mark = rest.firstRange(of: /⟦secret:[0-9]{1,18}⟧/) {
            result += replaceBare(in: String(rest[..<mark.lowerBound])) + rest[mark]
            rest = rest[mark.upperBound...]
        }
        return result + replaceBare(in: String(rest))
    }

    /// 值里字母数字都有才像密钥;只带一个数字又没有大写的(`us-east-1`、`parts[1]`)、路径与网址也常是这样,但它们是正常内容
    private static func standsOut(_ value: String) -> Bool {
        value.count >= bareMinimum && !value.hasPrefix("/") && !value.hasPrefix("~") && !value.contains("://")
            && value.contains { $0.isASCII && $0.isLetter } && value.contains { $0.isASCII && $0.isNumber }
            && (value.count { $0.isASCII && $0.isNumber } > 1 || value.contains { $0.isASCII && $0.isUppercase })
    }

    /// 私钥块的头尾是人人都一样的 BEGIN / END 行,拿来认截短的会误伤
    private static func hasDistinctEnds(_ value: String) -> Bool { !value.hasPrefix("-----BEGIN") }

    private func replaceBare(in text: String) -> String {
        // 整条的全换完再找截短的:两条密钥开头相同时,先找截短的会把另一条整的咬掉一半
        let present = bare.filter { Self.mentions($0, in: text) }
        guard !present.isEmpty else { return text }
        let whole = present.reduce(text) { current, value in
            refs[value].map { Self.replaceWhole(value, with: $0.text, in: current) } ?? current
        }
        return present.reduce(whole) { Self.replaceFragments(of: $1, in: $0) }
    }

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

    private static func replaceFragments(of value: String, in text: String) -> String {
        guard value.count > fragmentMinimum, hasDistinctEnds(value) else { return text }
        var current = text
        // 换进去的占位符不含密钥的字,每换一处就少一处,循环一定停
        while let head = current.range(of: String(value.prefix(fragmentMinimum)), options: .literal) {
            let length = zip(current[head.lowerBound...], value).prefix { $0 == $1 }.count
            current.replaceSubrange(head.lowerBound..<current.index(head.lowerBound, offsetBy: length), with: SecretRedactor.placeholder)
        }
        while let tail = current.range(of: String(value.suffix(fragmentMinimum)), options: .literal) {
            let length = zip(current[..<tail.upperBound].reversed(), value.reversed()).prefix { $0 == $1 }.count
            current.replaceSubrange(current.index(tail.upperBound, offsetBy: -length)..<tail.upperBound, with: SecretRedactor.placeholder)
        }
        return current
    }
}
