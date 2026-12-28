import Foundation

/// 网址里层层编码的文字
public enum WebText {
    /// 解到不变为止(至多五层),每一层都交出来
    public static func layers(_ text: String) -> [String] {
        var result = [text]
        for _ in 0..<5 {
            guard let last = result.last, last.contains("%") else { break }
            let next = decoded(last)
            if next == last { break }
            result.append(next)
        }
        return result
    }

    /// 能解的 `%XX` 都解开,解不了的原样留着:一个坏转义不能让整串都不解
    private static func decoded(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
               let value = UInt8(String(decoding: bytes[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                out.append(value)
                index += 3
            } else {
                out.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
