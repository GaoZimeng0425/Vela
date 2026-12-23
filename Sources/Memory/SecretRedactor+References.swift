import Foundation

extension SecretRedactor {
    /// 文本里已有的金库引用(`⟦secret:N⟧`,ADR-0040)套规则时怎么不被拆坏:先换成一对正常文本里不会有的字符夹着序号,
    /// 套完再换回来。不换的话,引用里的 `secret:` 会被键值规则当成键名、序号当成值
    /// (`password=⟦secret:12345678⟧` 会变成 `password=⟦secret:〔已抹掉的密钥〕⟧`),引用就再也解不开。
    /// 写法与 `SecretVault` 的 `SecretRef` 一致——两个模块都是叶子、互不认识,由 `SecretMaskerTests` 对账
    enum ReferenceShield {
        /// 补充私有区的两个字符:没有字体给它们画东西,屏幕与文件里读不到
        static let opening = "\u{10FEF0}"
        static let closing = "\u{10FEF1}"

        // 两条正则都是写死的常量,编不过是代码错误
        // swiftlint:disable:next force_try
        private static let reference = try! NSRegularExpression(pattern: "⟦secret:([0-9]{1,18})⟧")
        // swiftlint:disable:next force_try
        private static let shielded = try! NSRegularExpression(pattern: "\u{10FEF0}([0-9]{1,18})\u{10FEF1}")

        static func raise(_ text: String) -> String {
            guard text.contains("⟦secret:") else { return text }
            return replace(reference, in: text, with: opening + "$1" + closing)
        }

        static func lower(_ text: String) -> String {
            guard text.contains(opening) else { return text }
            return replace(shielded, in: text, with: "⟦secret:$1⟧")
        }

        private static func replace(_ pattern: NSRegularExpression, in text: String, with template: String) -> String {
            pattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
        }
    }
}
