import Foundation

/// 外来 JSON 解码之前先数嵌套层数:解码器与之后的编码都是递归的,几百层就能让整个进程崩掉(不到 3 KB)。
/// 按字节数,字符串里的括号不算;不合法的 JSON 也照数,交给解码器去报。
/// 按字节数只对 UTF-8 成立,而解码器还认 UTF-16 / UTF-32:带 0x00 字节的一律不收(UTF-8 的 JSON 里不会有)
enum JSONDepth {
    static let limit = 64

    private static func exceedsLimit(_ data: Data) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
                if depth > limit { return true }
            case UInt8(ascii: "]"), UInt8(ascii: "}"): depth -= 1
            default: break
            }
        }
        return false
    }

    /// 要拦下的回应;nil = 可以去解码
    static func refusal(for data: Data) -> WebhookResponse? {
        if data.contains(0) { return WebhookResponse(status: 400, message: "正文要用 UTF-8,里面不能有 0x00 字节") }
        // 只有对象与数组会递归:纯文本正文里没配对的括号不算
        guard opensContainer(data), exceedsLimit(data) else { return nil }
        return WebhookResponse(status: 400, message: "JSON 嵌套超过 \(limit) 层")
    }

    /// 头一个有内容的字节(跳过空白与 UTF-8 BOM)是不是 [ 或 {
    private static func opensContainer(_ data: Data) -> Bool {
        let bom: Set<UInt8> = [0xEF, 0xBB, 0xBF]
        let first = data.first { $0 > 0x20 && !bom.contains($0) }
        return first == UInt8(ascii: "[") || first == UInt8(ascii: "{")
    }
}
