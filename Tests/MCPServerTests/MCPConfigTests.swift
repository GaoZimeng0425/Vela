import Foundation
import Testing
@testable import MCPServer

/// ~/.vela/mcp.json(ADR-0018 第 2 条;远程 HTTP 是 2026-12-17 加的):解析、校验、遮蔽、${变量} 的展开。
@Suite("MCPConfig", .timeLimit(.minutes(1)))
struct MCPConfigTests {
    private func parse(_ text: String) -> Result<MCPConfig, MCPConfigErrors> {
        MCPConfig.parse(Data(text.utf8))
    }

    private func problems(_ text: String) -> [String] {
        guard case .failure(let errors) = parse(text) else { return [] }
        return errors.problems
    }

    private func server(_ text: String) throws -> MCPServerConfig {
        try parse(text).get().servers[0]
    }

    @Test("本地与远程两种都读得出;按名字排;startupSeconds 可省")
    func parsesBothTransports() throws {
        let config = try parse(#"""
        {"servers": [
          {"name": "zeta", "url": "https://mcp.example.com/mcp", "headers": {"Authorization": "Bearer abc"}, "startupSeconds": 90},
          {"name": "fs", "command": "npx", "args": ["-y", "server-fs", "~/Notes"], "env": {"LANG": "zh_CN.UTF-8"}},
          {"name": "local", "url": "http://127.0.0.1:8931/mcp"}
        ]}
        """#).get()
        #expect(config.servers.map(\.name) == ["fs", "local", "zeta"])
        #expect(config.servers[0].transport == .stdio(command: "npx", args: ["-y", "server-fs", "~/Notes"], env: ["LANG": "zh_CN.UTF-8"]))
        #expect(config.servers[0].startupSeconds == 30)
        #expect(config.servers[1].transport == .http(url: URL(string: "http://127.0.0.1:8931/mcp")!, headers: [:]))
        #expect(config.servers[2].startupSeconds == 90)
        #expect(config.server(named: "zeta")?.startupSeconds == 90)
        #expect(config.server(named: "nope") == nil)
        #expect(try parse("{}").get() == MCPConfig.empty)
        #expect(try parse(#"{"servers": []}"#).get() == MCPConfig.empty)
    }

    static let eitherMessage = "要有 command(本地 server 的一条命令)或 url(远程 server 的地址)其中一个"
    static let startupMessage = "的 startupSeconds 要是 5–300 之间的整数"

    @Test("错处一次报全(按位置排),整份不采用")
    func rejectsAllProblems() {
        let found = problems(#"""
        {"extra": 1, "servers": [
          {"name": "Bad", "command": "npx"},
          {"name": "ok", "url": "https://a.example/", "headers": {"X-Token": "s"}, "args": ["x"]},
          {"name": "ok", "url": "https://a.example/"},
          {"name": "both", "command": "npx", "url": "https://a.example/"},
          {"name": "neither", "args": []},
          {"name": "blank", "command": "  "},
          {"name": "types", "command": "npx", "args": "x", "env": {"A": 1}, "startupSeconds": 2.5},
          {"name": "with-headers", "command": "npx", "headers": {"X": "y"}},
          {"name": "with-env", "url": "https://a.example/", "env": {"A": "b"}, "startupSeconds": 2},
          {"name": "unknown-field", "command": "npx", "cwd": "/tmp"},
          "nope"
        ]}
        """#)
        let expected = [
            "最外层有认不得的字段「extra」(只认 servers)",
            "servers[0] 的 name 要是 1–32 个小写字母、数字、- 或 _,以字母或数字开头,不含连续下划线、不以 _ 结尾",
            "servers[1](ok) 的 args 只能和 command 一起用",
            "servers[2](ok) 名字「ok」重复了",
            "servers[3](both) " + Self.eitherMessage,
            "servers[4](neither) " + Self.eitherMessage,
            "servers[5](blank) 的 command 要是非空的命令(如 npx、uvx 或程序的完整路径)",
            "servers[6](types) " + Self.startupMessage,
            "servers[6](types) 的 args 要是字符串数组 […]",
            "servers[6](types) 的 env 要是对象 {…},值都是字符串",
            "servers[7](with-headers) 的 headers 只能和 url 一起用(本地 server 不发 HTTP 请求)",
            "servers[8](with-env) " + Self.startupMessage,
            "servers[8](with-env) 的 env 只能和 command 一起用",
            "servers[9](unknown-field) 有认不得的字段「cwd」(只认 args、command、env、headers、name、startupSeconds、url)",
            "servers[10] 要是对象 {…}",
        ]
        #expect(found.count == expected.count, "条数:实际 \(found.count),应为 \(expected.count)")
        for (index, wanted) in expected.enumerated() where found.count > index {
            #expect(found[index] == wanted, "第 \(index) 条,实际:「\(found[index])」")
        }
        #expect(problems("nope") == ["不是合法的 JSON"])
        #expect(problems("[]") == ["最外层要是一个对象 {…}"])
        #expect(problems(#"{"servers": {}}"#) == ["servers 要是数组 […]"])
        #expect(problems(#"{"servers": [{"url": "https://a.example/"}]}"#).count == 1)
    }

    @Test("远程地址:带主机名的 https;明文 http 只认本机;不收 # 片段与写在地址里的账号密码")
    func urlRules() {
        for good in ["https://mcp.example.com/mcp", "https://api.githubcopilot.com/mcp/", "http://localhost:8080/mcp",
                     "http://127.0.0.1:8931/mcp", "http://[::1]:8931/mcp", "http://a.localhost/mcp", "HTTPS://A.EXAMPLE/x"] {
            #expect(MCPServerConfig.acceptable(url: URL(string: good)!), "\(good)")
        }
        for bad in ["ftp://a.example/x", "http://a.example/x", "http://10.0.0.2/x", "https:///mcp", "https://a.example/x#frag",
                    "https://user:pass@a.example/x", "a.example/x"] {
            #expect(!MCPServerConfig.acceptable(url: URL(string: bad)!), "\(bad)")
        }
        #expect(problems(#"{"servers": [{"name": "a", "url": "http://a.example/x"}]}"#) == [
            "servers[0](a) 的 url 要是 http(s) 地址并带主机名,不带 # 片段、不把账号密码写在地里(放进 headers);"
                + "非 https 的只认本机(localhost、127.0.0.1、::1)",
        ])
    }

    @Test("请求头:名字要是合法的 token,值里不许有换行或控制字符(能折行伪造请求头)")
    func headerRules() {
        #expect(problems(#"{"servers": [{"name": "a", "url": "https://a.example/", "headers": {"X Bad": "1", "Good-Header_1": "a\r\nInjected: 1"}}]}"#)
            == ["servers[0](a) 的 headers 里「Good-Header_1」的值带换行或控制字符",
                "servers[0](a) 的 headers 里「X Bad」不是合法的请求头名字"])
        #expect(problems(#"{"servers": [{"name": "a", "url": "https://a.example/", "headers": {"X": 1}}]}"#)
            == ["servers[0](a) 的 headers 要是对象 {…},值都是字符串"])
    }

    @Test("server 名的写法:不含连续下划线(工具名靠两个下划线分段)")
    func nameRule() {
        for good in ["a", "github", "fs-1", "a_b", "9k"] { #expect(MCPServerConfig.isValidName(good), "\(good)") }
        for bad in ["", "GitHub", "_a", "-a", "a__b", "a_", "a b", "名字", String(repeating: "a", count: 33)] {
            #expect(!MCPServerConfig.isValidName(bad), "\(bad)")
        }
    }

    @Test("打印与反射时 env 与 headers 的值遮住,args 与地址照露")
    func masksSecrets() throws {
        let config = try parse(#"""
        {"servers": [
          {"name": "gh", "url": "https://mcp.example.com/", "headers": {"Authorization": "Bearer sk-秘密"}},
          {"name": "fs", "command": "npx", "args": ["-y", "server-fs"], "env": {"TOKEN": "abc123"}}
        ]}
        """#).get()
        for text in ["\(config)", String(reflecting: config),
                     Mirror(reflecting: config.servers[0]).children.map { "\($0.label ?? "")=\($0.value)" }.joined(),
                     Mirror(reflecting: config.servers[1]).children.map { "\($0.label ?? "")=\($0.value)" }.joined()] {
            #expect(!text.contains("sk-秘密") && !text.contains("abc123"), "\(text)")
        }
        let shown = "\(config)"
        #expect(shown.contains("Authorization") && shown.contains("TOKEN"))
        #expect(shown.contains("https://mcp.example.com/") && shown.contains("server-fs"))
    }

    @Test("${变量} 取自环境变量;本地 server 的环境 = 进程环境并上写的 env;远程的请求头同理")
    func variableExpansion() throws {
        let environment = ["HOME": "/Users/x", "TOKEN": "t0", "PATH": "/usr/bin"]
        let local = try server(#"{"servers": [{"name": "a", "command": "npx", "env": {"A": "${TOKEN}", "C": "x${HOME}"}}]}"#)
        #expect(try local.environment(inheriting: environment) == ["HOME": "/Users/x", "TOKEN": "t0", "PATH": "/usr/bin", "A": "t0", "C": "x/Users/x"])
        // 没闭合的 ${ 不当成引用,原文留着
        let odd = try server(#"{"servers": [{"name": "a", "command": "npx", "env": {"A": "a${b c${TOKEN}"}}]}"#)
            .environment(inheriting: environment)["A"]
        #expect(odd == "a${b ct0")
        // 远程 server 没有环境变量可给;本地 server 没有请求头
        let remote = try server(#"{"servers": [{"name": "a", "url": "https://a.example/", "headers": {"Authorization": "Bearer ${TOKEN}"}}]}"#)
        #expect(try remote.resolvedHeaders(in: environment) == ["Authorization": "Bearer t0"])
        #expect(try remote.environment(inheriting: environment) == environment)
        #expect(try local.resolvedHeaders(in: environment).isEmpty)
    }

    @Test("只给点了名的变量:写了 ${变量} 的拿得到,没写的 server 的环境里没有它")
    func variablesGivenOnlyWhenNamed() throws {
        let environment = ["HOME": "/Users/x"]
        let named = ["MODEL_KEY": "k0"]
        let asking = try server(#"{"servers": [{"name": "a", "command": "npx", "env": {"KEY": "${MODEL_KEY}"}}]}"#)
        #expect(try asking.environment(inheriting: environment, named: named) == ["HOME": "/Users/x", "KEY": "k0"])
        let silent = try server(#"{"servers": [{"name": "a", "command": "npx"}]}"#)
        #expect(try silent.environment(inheriting: environment, named: named) == environment)
    }

    @Test("引用了没定义的环境变量:整项不启动,报出是哪几个")
    func unresolvedVariables() throws {
        let environment = ["TOKEN": "t0"]
        let local = try server(#"{"servers": [{"name": "a", "command": "npx", "env": {"A": "${NOPE}", "B": "x${ALSO_NOPE}${TOKEN}"}}]}"#)
        #expect(throws: MCPConfigProblem.unresolvedVariables(["ALSO_NOPE", "NOPE"])) {
            _ = try local.environment(inheriting: environment)
        }
        let remote = try server(#"{"servers": [{"name": "a", "url": "https://a.example/", "headers": {"X": "${NOPE}"}}]}"#)
        #expect(throws: MCPConfigProblem.unresolvedVariables(["NOPE"])) {
            _ = try remote.resolvedHeaders(in: environment)
        }
    }

    @Test("本机只认 localhost、::1 与 127.0.0.0/8 的 IPv4 字面量", arguments: [
        ("http://127.0.0.1/x", true), ("http://127.9.8.7/x", true), ("http://localhost:1/x", true),
        ("http://127.0.0.1.evil.example/x", false), ("http://127.evil.example/x", false), ("http://127.1.1.300/x", false),
    ])
    func loopback(url: String, allowed: Bool) throws {
        #expect(MCPServerConfig.acceptable(url: try #require(URL(string: url))) == allowed)
    }
}
