import Foundation
import Testing

/// ZCode 这边接 Ruflo 的接线(AGENTS.md「开发流程」):工作区级 `.zcode/config.json` 里的工具服务和钩子,
/// 必须和 Claude Code 那边的 `.mcp.json`、`.claude/settings.json` 说的是同一件事。两边各写一份、没人对账的话,
/// Ruflo 升级改写了那边,这边就悄悄落后——所以照着源头逐条比
@Suite("ZCode 接 Ruflo 的接线与 Claude Code 那边一致", .timeLimit(.minutes(1)))
struct ZcodeRufloWiringTests {
    private static let root = URL(fileURLWithPath: #filePath)  // Tests/VelaTests/本文件 → 仓库根
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// ZCode 认的钩子事件只有这 7 种(它自带的配置指南里写死的)。Ruflo 另用的压缩前、会话结束、子代理结束挂不上
    private static let zcodeEvents: Set<String> = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
                                                   "PostToolUse", "PostToolUseFailure", "Stop"]

    private static func load(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent(path))
        let parsed = try JSONSerialization.jsonObject(with: data)
        return try #require(parsed as? [String: Any], "\(path) 不是一份 JSON 对象")
    }

    /// `dictionary[key]` 那一层,必须是对象
    private static func table(_ key: String, in dictionary: [String: Any]) throws -> [String: Any] {
        try #require(dictionary[key] as? [String: Any], "缺 \(key),或它不是对象")
    }

    /// 一份钩子配置按事件列出来,一组一行:事件、匹配规则、组里各条的命令。两边各自列出来,行与行一样就是一致
    private static func hookGroups(_ events: [String: Any]) throws -> [String] {
        var lines: [String] = []
        for event in events.keys.sorted() {
            let entries = try #require(events[event] as? [[String: Any]], "\(event) 的钩子不是数组")
            for entry in entries {
                let hooks = try #require(entry["hooks"] as? [[String: Any]], "\(event) 有一组没有 hooks")
                let commands = hooks.map { ($0["command"] as? String) ?? "" }.joined(separator: " ‖ ")
                lines.append("\(event) | \(entry["matcher"] as? String ?? "(全部)") | \(commands)")
            }
        }
        return lines
    }

    @Test("工具服务:ZCode 起的是和 Claude Code 同一个 Ruflo 服务(同一条命令、同一套环境变量)")
    func mcpServerMatchesClaudeCode() throws {
        let claude = try Self.table("claude-flow", in: Self.table("mcpServers", in: Self.load(".mcp.json")))
        let zcode = try Self.table("ruflo", in: Self.table("servers", in: Self.table("mcp", in: Self.load(".zcode/config.json"))))
        #expect(zcode["type"] as? String == "stdio")
        // ZCode 那边经一层 shell 起:${HOME} 由 shell 展开,不靠 ZCode 认不认这个写法;先挪到项目根再起——
        // Ruflo 的记忆库按进程当前目录找(.swarm/),起错目录就写进别的库
        let command = try #require(claude["command"] as? String)
        let arguments = try #require(claude["args"] as? [String])
        let project = #"cd "${ZCODE_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-.}}" 2>/dev/null; "#
        #expect(zcode["command"] as? String == "/bin/sh")
        #expect(zcode["args"] as? [String] == ["-c", "\(project)exec \"\(command)\" \(arguments.joined(separator: " "))"])
        #expect(zcode["env"] as? [String: String] == claude["env"] as? [String: String])
    }

    @Test("钩子:ZCode 认的事件,挂的命令和匹配规则与 Claude Code 那边逐条一样;认不得的不挂;出错不拦操作")
    func hooksMirrorClaudeCode() throws {
        let claude = try Self.table("hooks", in: Self.load(".claude/settings.json"))
        let hooks = try Self.table("hooks", in: Self.load(".zcode/config.json"))
        #expect(hooks["enabled"] as? Bool == true)
        let events = try Self.table("events", in: hooks)
        #expect(Set(events.keys).isSubset(of: Self.zcodeEvents))
        let supported = try Self.hookGroups(claude).filter { Self.zcodeEvents.contains(String($0.split(separator: " | ")[0])) }
        #expect(!supported.isEmpty)
        #expect(try Self.hookGroups(events) == supported)
        for event in events.keys.sorted() {
            let entries = try #require(events[event] as? [[String: Any]])
            for entry in entries {
                for hook in try #require(entry["hooks"] as? [[String: Any]]) {
                    // 钩子自己出错(脚本不在、看不懂输入)不能把 ZCode 会话里的操作拦下来
                    #expect(hook["onError"] as? String == "allow")
                    #expect((hook["timeoutMs"] as? Int ?? 0) > 0)
                }
            }
        }
    }

    @Test("技能:ZCode 这边的技能目录链到 Ruflo 的技能目录")
    func skillsLinkToRufloSkills() throws {
        let link = Self.root.appendingPathComponent(".zcode/skills")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "../.claude/skills")
        #expect(FileManager.default.fileExists(atPath: link.path))
    }
}
