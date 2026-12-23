import Foundation

/// 密钥在文本里的引用(ADR-0040 第 3 节第 2 条):真值在金库里,文本里只留 `⟦secret:N⟧`。
/// N 是金库发出的序号。写法用「⟦ ⟧」这对不常出现在正常文本里的字符;认领要求数字紧跟开标、
/// 闭标紧跟数字——嵌套、残缺、负数与非数字都算没有引用,原样留在文本里。
public struct SecretRef: Hashable, Sendable {
    /// 金库发出的序号,从 1 起
    public let id: Int

    /// 序号从 1 起;0 与负数不成引用
    public init?(id: Int) {
        guard id >= 1 else { return nil }
        self.id = id
    }

    /// 开标
    public static let openingMark = "⟦secret:"

    /// 闭标
    public static let closingMark = "⟧"

    /// 写进文本的形态
    public var text: String { Self.openingMark + String(id) + Self.closingMark }

    // MARK: - 认出与替换

    /// 文本里的全部引用,按首次出现的顺序,重复的只留一条(给取真值用)
    public static func all(in text: String) -> [SecretRef] {
        var seen = Set<SecretRef>()
        return occurrences(in: text).compactMap { seen.insert($0.ref).inserted ? $0.ref : nil }
    }

    /// 把文本里的每个引用换成 `resolve` 给的东西;返回 nil(取不到真值)就原样保留那个引用。
    /// 单遍扫描:换进去的内容不再回扫——真值里恰好长得像引用也不会被再认一遍
    public static func replacing(in text: String, using resolve: (_ ref: SecretRef) -> String?) -> String {
        var result = ""
        var cursor = text.startIndex
        for occurrence in occurrences(in: text) {
            result += text[cursor..<occurrence.range.lowerBound]
            if let replacement = resolve(occurrence.ref) {
                result += replacement
            } else {
                result += text[occurrence.range]
            }
            cursor = occurrence.range.upperBound
        }
        return result + text[cursor...]
    }

    // MARK: - 扫描

    /// 一次出现:在文本里的范围(含两端的标记)与认出来的引用
    struct Occurrence {
        let range: Range<String.Index>
        let ref: SecretRef
    }

    /// 全部引用的出现位置;残缺的(`⟦secret:` 后面没跟数字加闭标)跳过开标接着找,嵌套时内层照认
    private static func occurrences(in text: String) -> [Occurrence] {
        var result: [Occurrence] = []
        var cursor = text.startIndex
        while let opening = text.range(of: openingMark, options: .literal, range: cursor..<text.endIndex) {
            var digits = opening.upperBound
            while digits < text.endIndex, ("0"..."9").contains(text[digits]) {
                digits = text.index(after: digits)
            }
            if let ref = Self.ref(digits: digits, after: opening.upperBound, in: text) {
                result.append(Occurrence(range: opening.lowerBound..<text.index(after: digits), ref: ref))
                cursor = text.index(after: digits)
            } else {
                cursor = opening.upperBound
            }
        }
        return result
    }

    /// 数字段与紧随的闭标合成引用;空段、闭标不紧跟、非数字、超出整数范围的数都不算
    private static func ref(digits: String.Index, after lower: String.Index, in text: String) -> SecretRef? {
        guard digits > lower, digits < text.endIndex, text[digits] == Character(closingMark) else { return nil }
        guard let id = Int(text[lower..<digits]) else { return nil }
        return SecretRef(id: id)
    }
}
