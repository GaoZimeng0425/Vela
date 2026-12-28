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
    /// 模型接口允许的函数名长度上限
    public static let maxLength = QualifiedToolName.maxLength

    /// 拼出工具目录里的名字(清洗与超长截短见 `QualifiedToolName`)。
    /// `server` 是配置里校验过的名字(小写字母、数字、-、_,不带连续下划线);`tool` 是 server 自报的,什么字符都可能有
    public static func make(server: String, tool: String) -> String {
        QualifiedToolName.make(prefix: prefix, owner: server, name: tool)
    }

    /// 给一个 server 的全部工具各拼一个互不相同的名字(与 `tools` 一一对应)。
    /// 单独拼会撞名的(「a.b」与「a_b」清洗后一样):先到的照常,后到的尾部补原名的短哈希——两个工具都留着,调用按原名各走各的。
    /// 补了哈希还撞的给 nil(两个原名的哈希恰好一样,清洗后又同名)
    public static func make(server: String, tools: [String]) -> [String?] {
        var used: Set<String> = []
        return tools.map { tool in
            let plain = make(server: server, tool: tool)
            if used.insert(plain).inserted { return plain }
            let hashed = QualifiedToolName.withHash(prefix: prefix, owner: server, name: tool)
            return used.insert(hashed).inserted ? hashed : nil
        }
    }

    /// 超长截短过的名字:工具原名看不全
    public static func isShortened(_ name: String) -> Bool {
        QualifiedToolName.isShortened(name)
    }

    /// 是不是 MCP 工具
    public static func isMCP(_ name: String) -> Bool {
        name.hasPrefix(prefix)
    }

    /// 从名字里读出 server 与工具(工具是清洗过的名字)。不是 MCP 工具名或缺一段的返回 nil
    public static func split(_ name: String) -> (server: String, tool: String)? {
        QualifiedToolName.split(name, prefix: prefix).map { ($0.owner, $0.name) }
    }

    static func shortHash(server: String, tool: String) -> String {
        QualifiedToolName.shortHash(owner: server, name: tool)
    }
}
