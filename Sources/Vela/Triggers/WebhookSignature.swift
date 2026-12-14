import CryptoKit
import Foundation

/// Webhook 验签(2026-12-14 拍板):HMAC-SHA256,只签正文,头格式与 GitHub 相同——`sha256=<64 位十六进制>`。
/// 比较用 CryptoKit 的 isValidAuthenticationCode(常量时间)。
enum WebhookSignature {
    /// 解签名头:格式不对返回 nil(读正文之前就回 401)
    static func parse(_ header: String) -> Data? {
        let prefix = "sha256="
        guard header.hasPrefix(prefix), let mac = hexBytes(header.dropFirst(prefix.count)), mac.count == SHA256.byteCount else {
            return nil
        }
        return mac
    }

    static func isValid(_ mac: Data, body: Data, secret: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: body, using: SymmetricKey(data: Data(secret.utf8)))
    }

    /// 给测试与调用方示例用:算出签名头的值
    static func header(body: Data, secret: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data(secret.utf8)))
        return "sha256=" + mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func hexBytes(_ text: Substring) -> Data? {
        guard text.count % 2 == 0, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var bytes = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
