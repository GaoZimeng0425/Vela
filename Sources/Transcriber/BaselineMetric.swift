import Foundation

/// 中英混合字错率口径(工单 04):
/// - 分词:CJK 表意文字一字符一个 token;连续拉丁字母/数字一个词 token;
///   标点(含全角、连字符)与空白是分隔符;拉丁大小写不敏感。
/// - 错误率 = token 序列编辑距离(插/删/改各计 1)÷ 参考 token 数;
///   参考为空时口径失效,两者都空算 0、hyp 非空返回 nil(调用方按缺失计)。
public enum MixedTextMetric {
    public static func tokens(_ text: String) -> [String] {
        var result: [String] = []
        var latin = ""
        func flush() {
            if !latin.isEmpty { result.append(latin); latin = "" }
        }
        for scalar in text.unicodeScalars {
            if isLatinWord(scalar) {
                latin += String(Character(scalar)).lowercased()
            } else if isCJK(scalar) {
                flush()
                result.append(String(scalar))
            } else {
                flush()  // 标点、空白、其它符号:分隔
            }
        }
        flush()
        return result
    }

    public static func errorRate(hyp: String, ref: String) -> Double? {
        let h = tokens(hyp)
        let r = tokens(ref)
        if r.isEmpty { return h.isEmpty ? 0 : nil }
        return Double(levenshtein(h, r)) / Double(r.count)
    }

    /// token 序列编辑距离(两行 DP)。
    static func levenshtein(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for (i, x) in a.enumerated() {
            curr[0] = i + 1
            for (j, y) in b.enumerated() {
                curr[j + 1] = x == y ? prev[j] : min(prev[j] + 1, curr[j] + 1, prev[j + 1] + 1)
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    /// 拉丁字母与数字:连成一个词 token(GPT-4 的连字符是标点,拆成 gpt / 4)。
    private static func isLatinWord(_ s: Unicode.Scalar) -> Bool {
        (s >= "A" && s <= "Z") || (s >= "a" && s <= "z") || (s >= "0" && s <= "9")
    }

    /// CJK 统一表意文字(基本区 + 扩展 A)。注音符号/假名不在 zh-CN 语料口径内,按分隔符处理。
    private static func isCJK(_ s: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value)
    }
}
