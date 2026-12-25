import Foundation

/// 外来 JSON 解码之前先数嵌套层数:解码器与之后的编码都是递归的,几百层就能让整个进程崩掉(不到 3 KB)。
/// 按字节数,字符串里的括号不算;不合法的 JSON 也照数,交给解码器去报
enum JSONDepth {
    static let limit = 64

    static func exceedsLimit(_ data: Data) -> Bool {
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

    static let refusal = WebhookResponse(status: 400, message: "JSON 嵌套超过 \(limit) 层")
}
