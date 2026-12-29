import Foundation

/// 全文检索的分词(ADR-0053 决定 2):NFKC 规范化、小写;西文与数字按词;
/// 连续的汉字切成相邻两字一组(「周报写好了」→ 周报 / 报写 / 写好 / 好了),孤立的单独汉字保留自身。
/// 入库与查询共用同一份,切法一致才对得上。
public enum SearchTokenizer {
    /// 把一段话切成索引词
    public static func tokens(of text: String) -> [String] {
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        var tokens: [String] = []
        var word = "" // 西文与数字的词
        var han = "" // 连续的汉字
        func flushWord() {
            guard !word.isEmpty else { return }
            tokens.append(word)
            word = ""
        }
        func flushHan() {
            guard !han.isEmpty else { return }
            let characters = Array(han)
            if characters.count == 1 {
                tokens.append(han)
            } else {
                for index in 0..<(characters.count - 1) { tokens.append(String(characters[index...(index + 1)])) }
            }
            han = ""
        }
        for character in folded {
            if isHan(character) {
                flushWord()
                han.append(character)
            } else if character.isLetter || character.isNumber {
                flushHan()
                word.append(character)
            } else {
                flushWord()
                flushHan()
            }
        }
        flushWord()
        flushHan()
        return tokens
    }

    /// 汉字与假名:连续成串的都按相邻两字切(NFKC 之后兼容表意文字已折叠过来)
    static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x2E80...0x2EFF, // 部首
                 0x3040...0x30FF, // 假名
                 0x3400...0x4DBF, // 扩展 A
                 0x4E00...0x9FFF, // 统一表意
                 0xF900...0xFAFF, // 兼容表意
                 0x20000...0x2FA1F: // 扩展 B 起
                true
            default:
                false
            }
        }
    }
}
