import Foundation

/// 「前缀 + 归属 + __ + 名字」这种工具名的拼与拆,`MCPToolName` 与 `PluginToolName` 共用
enum QualifiedToolName {
    /// 归属与名字之间的分隔(两个下划线)。归属里不许出现连续下划线(配置与清单校验把关),所以按第一处分
    static let separator = "__"
    /// 模型接口允许的函数名长度上限
    static let maxLength = 64
    /// 超长截短后补在尾部的短哈希位数
    static let hashLength = 6

    /// `name` 什么字符都可能有:不是字母、数字、下划线、连字符的换成下划线,换完成空串的叫 tool。
    /// 拼出来超过上限的把名字截短,尾部补两个原名的短哈希:不同的截短后还分得开,同一个每次拼出来都一样
    static func make(prefix: String, owner: String, name: String) -> String {
        let full = prefix + owner + separator + sanitize(name)
        guard full.count > maxLength else { return full }
        return withHash(prefix: prefix, owner: owner, name: name)
    }

    /// 清洗后的名字截到放得下哈希为止,再接「-哈希」。超长截短与撞名分开都用这一种写法
    static func withHash(prefix: String, owner: String, name: String) -> String {
        let head = prefix + owner + separator
        let hash = shortHash(owner: owner, name: name)
        let room = maxLength - head.count - hash.count - 1
        let kept = room > 0 ? String(sanitize(name).prefix(room)) : ""
        return head + kept + "-" + hash
    }

    /// 超长截短过的名字(正好顶到上限、尾部是哈希):原名看不全
    static func isShortened(_ name: String) -> Bool {
        name.count == maxLength && name.range(of: "-[0-9a-f]{\(hashLength)}$", options: .regularExpression) != nil
    }

    /// 前缀对不上、分隔符前没有归属、或分隔符后没有名字的,返回 nil
    static func split(_ full: String, prefix: String) -> (owner: String, name: String)? {
        guard full.hasPrefix(prefix) else { return nil }
        let rest = full.dropFirst(prefix.count)
        guard let cut = rest.range(of: separator) else { return nil }
        let owner = String(rest[..<cut.lowerBound])
        let name = String(rest[cut.upperBound...])
        guard !owner.isEmpty, !name.isEmpty else { return nil }
        return (owner, name)
    }

    static func sanitize(_ name: String) -> String {
        let cleaned = String(name.unicodeScalars.map { scalar in
            let kept = ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
                || scalar == "_" || scalar == "-"
            return kept ? Character(scalar) : "_"
        })
        return cleaned.isEmpty ? "tool" : cleaned
    }

    /// 归属与原名的 FNV-1a 64 位,取低 24 位写成 6 位十六进制。
    /// AgentCore 是零依赖的叶子,不引 CryptoKit;哈希只用来把截短后撞名的分开,手写一个就够。
    /// 不用 `hashValue`:它每个进程随机撒盐,同一个工具重启后名字会变
    static func shortHash(owner: String, name: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (owner + "/" + name).utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let digits = String(hash & 0xff_ffff, radix: 16)
        return String(repeating: "0", count: max(hashLength - digits.count, 0)) + digits
    }
}
