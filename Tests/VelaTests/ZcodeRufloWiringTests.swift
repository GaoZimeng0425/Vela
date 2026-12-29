import Foundation
import Testing

/// ZCode 这边接 Ruflo 的接线(AGENTS.md「开发流程」):工作区级 `.zcode/config.json` 里的工具服务和钩子,
/// 必须和 Claude Code 那边的 `.mcp.json`、`.claude/settings.json` 说的是同一件事。两边各写一份、没人对账的话,
/// Ruflo 升级改写了那边,这边就悄悄落后——所以照着源头逐条比
@Suite("ZCode 接 Ruflo 的接线与 Claude Code 那边一致", .timeLimit(.minutes(1)))
struct ZcodeRufloWiringTests {
    private static let root = URL(fileURLWithPath: #filePath) // Tests/VelaTests/本文件 → 仓库根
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

    /// 一份钩子配置摊平成一条钩子一条:(事件, 匹配规则, 钩子)。匹配规则没写的记作「(全部)」
    private static func hookRows(_ events: [String: Any]) throws -> [(event: String, matcher: String, hook: [String: Any])] {
        var rows: [(event: String, matcher: String, hook: [String: Any])] = []
        for event in events.keys.sorted() {
            for entry in try #require(events[event] as? [[String: Any]], "\(event) 的钩子不是数组") {
                for hook in try #require(entry["hooks"] as? [[String: Any]], "\(event) 有一组没有 hooks") {
                    rows.append((event, entry["matcher"] as? String ?? "(全部)", hook))
                }
            }
        }
        return rows
    }

    /// 一条钩子写成一行。类型、命令、时限、出错时的处置,改了任何一样这一行就不一样
    private static func line(_ row: (event: String, matcher: String, hook: [String: Any])) throws -> String {
        let hook = row.hook
        let timeout = try #require(hook["timeoutMs"] as? Int, "\(row.event) 的钩子没有写时限")
        return [row.event, row.matcher, hook["type"] as? String ?? "", hook["command"] as? String ?? "",
                "\(timeout)", hook["onError"] as? String ?? ""].joined(separator: " | ")
    }

    /// Claude Code 那边的一条钩子换成 ZCode 的写法,好逐行比。时限:那边 `timeout` 的单位是秒(里面写的 15000、10000、
    /// 5000 等于没上限,30 是真的 30 秒),ZCode 只收毫秒——同一个数当毫秒用,不足 1000 的按秒换,上限落到 5–30 秒。
    /// 没写类型就是 command;那边钩子出错本来就不拦操作,对应这边的 onError: allow
    private static func asZcodeHook(_ claudeHook: [String: Any]) throws -> [String: Any] {
        let timeout = try #require(claudeHook["timeout"] as? Int)
        return ["type": "command", "command": claudeHook["command"] as? String ?? "",
                "timeoutMs": timeout >= 1000 ? timeout : timeout * 1000, "onError": "allow"]
    }

    @Test("工具服务:ZCode 起的是和 Claude Code 同一个 Ruflo 服务(同一个启动脚本、同一套环境变量、落在仓库主目录)")
    func mcpServerMatchesClaudeCode() throws {
        let claude = try Self.table("claude-flow", in: Self.table("mcpServers", in: Self.load(".mcp.json")))
        let zcode = try Self.table("ruflo", in: Self.table("servers", in: Self.table("mcp", in: Self.load(".zcode/config.json"))))
        #expect(zcode["type"] as? String == "stdio")
        let command = try #require(claude["command"] as? String)
        let arguments = try #require(claude["args"] as? [String])
        // 配置里只写启动脚本的相对路径(ZCode 起服务时的工作目录就是这个工作区),参数不含空格:ZCode 存回这个文件时
        // 会把含空格的参数按空格拆成多段,拆开后 `sh -c` 只执行第一段(2026-12-22 实测)
        #expect(zcode["command"] as? String == "/bin/sh")
        let args = try #require(zcode["args"] as? [String])
        #expect(args == [".zcode/ruflo-mcp.sh"])
        #expect(args.allSatisfy { !$0.contains(" ") })
        // 2026-12-22 被改写的配置还给服务加了 `enabled: false`,整个服务不再启动;提交版里不能有这一项,有也只能是 true
        #expect(zcode["enabled"] == nil || zcode["enabled"] as? Bool == true)
        // 脚本起的是 .mcp.json 那边同一条命令,并多做两件事:先挪到仓库主目录(ZCode 没有不自动启动的开关,
        // 会话开在工作树里也会起一份,而 Ruflo 的记忆库按进程当前目录找 .swarm/;「git 的公共目录」的上一层就是主检出);
        // PATH 上没有 node 时用 ZCode 自带的那个(`ruflo` 的第一行是 `#!/usr/bin/env node`)
        let script = try String(contentsOf: Self.root.appendingPathComponent(".zcode/ruflo-mcp.sh"), encoding: .utf8)
        // 两支都起 .mcp.json 那条命令:PATH 上有 node 直接起,没有就用 ZCode 自带的 node 起
        #expect(script.contains("exec \"\(command)\" \(arguments.joined(separator: " "))"))
        #expect(script.contains("\"$NODE\" \"\(command)\" \(arguments.joined(separator: " "))"))
        #expect(script.contains("git rev-parse --git-common-dir"))
        #expect(script.contains("/.zcode/server/releases/*/runtime/node"))
        #expect(zcode["env"] as? [String: String] == claude["env"] as? [String: String])
    }

    /// Ruflo 的钩子都走仓库里的 `.claude/helpers/`。别的钩子(重活排队)靠 Claude Code 才有的 `CLAUDE_ENV_FILE`,不搬给 ZCode
    private static func isRuflo(_ row: (event: String, matcher: String, hook: [String: Any])) -> Bool {
        (row.hook["command"] as? String ?? "").contains(".claude/helpers/")
    }

    @Test("钩子:ZCode 认的事件,挂的 Ruflo 钩子与 Claude Code 那边逐条一样;认不得的不挂;时限按规则换算;出错不拦操作")
    func hooksMirrorClaudeCode() throws {
        let claude = try Self.table("hooks", in: Self.load(".claude/settings.json"))
        let config = try Self.table("hooks", in: Self.load(".zcode/config.json"))
        #expect(config["enabled"] as? Bool == true)
        let events = try Self.table("events", in: config)
        #expect(Set(events.keys).isSubset(of: Self.zcodeEvents))
        let shared = try Self.hookRows(claude).filter { Self.zcodeEvents.contains($0.event) }
        let claudeRows = shared.filter { Self.isRuflo($0) }
        #expect(!claudeRows.isEmpty)
        // 过滤没把 Ruflo 的漏掉:被滤掉的只能是排队那条和共用护栏
        #expect(shared.filter { !Self.isRuflo($0) }.allSatisfy { row in
            let command = row.hook["command"] as? String ?? ""
            return command.contains("queue.pl") || command.contains(".kit/ai/guard.sh")
        })
        let expected = try claudeRows.map { try Self.line(($0.event, $0.matcher, try Self.asZcodeHook($0.hook))) }
        let actual = try Self.hookRows(events).map { try Self.line($0) }
        #expect(!actual.isEmpty)
        #expect(actual == expected)
    }

    @Test("技能:ZCode 这边的技能目录链到 Ruflo 的技能目录")
    func skillsLinkToRufloSkills() throws {
        let link = Self.root.appendingPathComponent(".zcode/skills")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "../.claude/skills")
        #expect(FileManager.default.fileExists(atPath: link.path))
    }
}
