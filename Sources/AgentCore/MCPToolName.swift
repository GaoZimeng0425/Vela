import Foundation

/// MCP 工具在工具目录里的名字(ADR-0018 第 3 条;写法 2026-12-17 定):`mcp__<server>__<tool>`。
///
/// 决策记录原先写的是 `mcp:<server>/<tool>`。冒号和斜杠过不了模型接口对函数名的限制
/// (OpenAI:只能是 a-z、A-Z、0-9、下划线、连字符,最长 64),而 Vela 把工具名原样发出去,
/// 所以改成两个下划线分隔。名字是门控与 MCP 客户端之间唯一的约定:门控只认前缀、从名字里读出 server 与工具,
/// 不认识客户端本身(ADR-0022 第 6 条:Gate 经同一注册表覆盖,不开特权通道)。
public enum MCPToolName {
    /// MCP 工具名的前缀
    public static let prefix = "mcp__"
    /// server 与工具之间的分隔(两个下划线)。server 名里不许出现连续下划线(配置校验把关),所以按第一处分
    static let separator = "__"
    /// 模型接口允许的函数名长度上限
    public static let maxLength = 64
    /// 超长截短后补在尾部的短哈希位数
    static let hashLength = 6

    /// 拼出工具目录里的名字。
    ///
    /// `server` 是配置里校验过的名字(小写字母、数字、-、_,不带连续下划线);`tool` 是 server 自报的,什么字符都可能有:
    /// 不是字母、数字、下划线、连字符的换成下划线,换完成空串的叫 tool。拼出来超过 64 字的把工具名截短,
    /// 尾部补两个原名的短哈希:不同的工具截短后还分得开,同一个工具每次拼出来都一样。
    public static func make(server: String, tool: String) -> String {
        let cleaned = sanitize(tool)
        let full = prefix + server + separator + cleaned
        guard full.count > maxLength else { return full }
        return withHash(server: server, tool: tool)
    }

    /// 给一个 server 的全部工具各拼一个互不相同的名字(与 `tools` 一一对应)。
    /// 单独拼会撞名的(「a.b」与「a_b」清洗后一样):先到的照常,后到的尾部补原名的短哈希——两个工具都留着,调用按原名各走各的。
    /// 补了哈希还撞的给 nil(两个原名的哈希恰好一样,清洗后又同名)
    public static func make(server: String, tools: [String]) -> [String?] {
        var used: Set<String> = []
        return tools.map { tool in
            let plain = make(server: server, tool: tool)
            if used.insert(plain).inserted { return plain }
            let hashed = withHash(server: server, tool: tool)
            return used.insert(hashed).inserted ? hashed : nil
        }
    }

    /// 尾部带原名的短哈希:清洗后的名字截到放得下哈希为止,再接「-哈希」。超长截短与撞名分开都用这一种写法
    private static func withHash(server: String, tool: String) -> String {
        let head = prefix + server + separator
        let hash = shortHash(server: server, tool: tool)
        let room = maxLength - head.count - hash.count - 1
        let kept = room > 0 ? String(sanitize(tool).prefix(room)) : ""
        return head + kept + "-" + hash
    }

    /// 超长截短过的名字(正好顶到上限、尾部是哈希):工具原名看不全
    public static func isShortened(_ name: String) -> Bool {
        name.count == maxLength && name.range(of: "-[0-9a-f]{\(hashLength)}$", options: .regularExpression) != nil
    }

    /// 是不是 MCP 工具
    public static func isMCP(_ name: String) -> Bool {
        name.hasPrefix(prefix)
    }

    /// 从名字里读出 server 与工具(工具是清洗过的名字)。不是 MCP 工具、分隔符前没有 server 名、
    /// 或分隔符后没有工具名的,返回 nil
    public static func split(_ name: String) -> (server: String, tool: String)? {
        guard name.hasPrefix(prefix) else { return nil }
        let rest = name.dropFirst(prefix.count)
        guard let cut = rest.range(of: separator) else { return nil }
        let server = String(rest[..<cut.lowerBound])
        let tool = String(rest[cut.upperBound...])
        guard !server.isEmpty, !tool.isEmpty else { return nil }
        return (server, tool)
    }

    static func sanitize(_ tool: String) -> String {
        var cleaned = String(tool.unicodeScalars.map { scalar in
            let kept = ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
                || scalar == "_" || scalar == "-"
            return kept ? Character(scalar) : "_"
        })
        if cleaned.isEmpty { cleaned = "tool" }
        return cleaned
    }

    /// server 与工具原名的 FNV-1a 64 位,取低 24 位写成 6 位十六进制。
    /// AgentCore 是零依赖的叶子,不引 CryptoKit;哈希只用来把截短后撞名的工具分开,手写一个就够。
    /// 不用 `hashValue`:它每个进程随机撒盐,同一个工具重启后名字会变
    static func shortHash(server: String, tool: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (server + "/" + tool).utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let digits = String(hash & 0xff_ffff, radix: 16)
        return String(repeating: "0", count: max(hashLength - digits.count, 0)) + digits
    }
}
