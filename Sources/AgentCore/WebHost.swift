import Foundation

/// 主机名能不能读:本机与内网的一律不收(ADR-0048 第 9 条)。只看写法,不解析域名
enum WebHost {
    /// 收的话返回归一化后的主机(IPv6 不带方括号)
    static func check(_ raw: String) -> Result<String, WebAddress.Refusal> {
        var host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        while host.hasSuffix(".") { host.removeLast() }
        let refused = Result<String, WebAddress.Refusal>.failure(.init(reason: "不读本机与内网的地址:\(raw)"))
        guard !host.isEmpty else { return refused }
        if host.contains(":") {
            guard let bytes = ipv6(host), !isPrivate(v6: bytes) else { return refused }
            return .success(host)
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // 最后一段是数字的按 IPv4 认:十进制、十六进制、八进制、缩写都算
        if let last = labels.last, isNumber(last) {
            var address = in_addr()
            guard inet_aton(host, &address) == 1 else { return refused }
            let bytes = withUnsafeBytes(of: address.s_addr) { Array($0) }
            guard !isPrivate(v4: bytes) else { return refused }
            return .success(bytes.map(String.init).joined(separator: "."))
        }
        let local = ["localhost", "local", "internal", "arpa", "lan", "home", "corp", "localdomain"]
        guard labels.count > 1, labels.allSatisfy({ !$0.isEmpty }), !local.contains(String(labels[labels.count - 1])),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_") }) else {
            return refused
        }
        return .success(host)
    }

    private static func isNumber(_ label: Substring) -> Bool {
        if label.hasPrefix("0x") { return label.dropFirst(2).allSatisfy(\.isHexDigit) }
        return !label.isEmpty && label.allSatisfy(\.isNumber)
    }

    private static func ipv6(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    private static func isPrivate(v4 bytes: [UInt8]) -> Bool {
        let (a, b) = (bytes[0], bytes[1])
        switch a {
        case 0, 10, 127: return true
        case 100: return (64...127).contains(b)
        case 169: return b == 254
        case 172: return (16...31).contains(b)
        case 192: return b == 168 || (b == 0 && bytes[2] == 0)
        case 198: return b == 18 || b == 19
        default: return a >= 224
        }
    }

    /// 回环、未指定、唯一本地、链路本地、组播;里面裹着 IPv4 的(映射、NAT64、6to4)按那个 IPv4 判
    private static func isPrivate(v6 bytes: [UInt8]) -> Bool {
        if bytes[0] & 0xFE == 0xFC || bytes[0] == 0xFF { return true }
        if bytes[0] == 0xFE && bytes[1] & 0x80 == 0x80 { return true }
        let head = Array(bytes[0..<12])
        let mapped = head == [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF]
        let nat64 = head == [0, 0x64, 0xFF, 0x9B] + [UInt8](repeating: 0, count: 8)
        // 本地用的 NAT64 段整个算内网;`::ffff:0:a.b.c.d` 按里面的 IPv4 判
        if Array(bytes[0..<6]) == [0, 0x64, 0xFF, 0x9B, 0, 1] { return true }
        let translated = head == [UInt8](repeating: 0, count: 8) + [0xFF, 0xFF, 0, 0]
        // `::`、`::1` 与废弃的 IPv4 兼容写法都落在这里:前 96 位全零的一概按内网
        if head.allSatisfy({ $0 == 0 }) { return true }
        if mapped || translated || nat64 { return isPrivate(v4: Array(bytes[12..<16])) }
        if bytes[0] == 0x20 && bytes[1] == 0x02 { return isPrivate(v4: Array(bytes[2..<6])) }
        return false
    }
}
