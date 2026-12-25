import Foundation
import Testing
@testable import Plugins

private func services(_ body: String) -> Result<PluginManifest, PluginManifestError> {
    manifest(#"{"name": "p", "services": {"watch": "# + body + "}}")
}

private func action(_ fields: String) -> String? {
    message(services(#"{"command": "x", "actions": [{"# + fields + "}]}"))
}

/// 设计 b.5:每条文案一个用例。参数填错那一行在 PluginParameterTests
struct PluginManifestErrorTests {
    @Test func parameterNames() {
        func install(_ name: String) -> String? {
            action(#""name": "a", "description": "d", "inputSchema": {"type": "object", "properties": {"\#(name)": {}}}"#)
        }
        #expect(install("a.b-c_D1") == nil)
        #expect(install(String(repeating: "a", count: 64)) == nil)
        for bad in ["a b", "名字", "⟦secret:1⟧", "a\\nb", "", String(repeating: "a", count: 65)] {
            #expect(install(bad) != nil, "\(bad)")
        }
    }

    @Test func nothingThere() {
        #expect(message(FakeFolder(files: ["README.md": ""]).parse())
            == "这里没有插件:找不到 .claude-plugin/plugin.json,也没有 .mcp.json。")
    }

    @Test func collectionFromMarketplaceFile() {
        let folder = FakeFolder(files: [
            ".claude-plugin/marketplace.json": #"{"plugins": [{"source": "./tools/b"}, {"source": "./tools/a"}, {"source": {"x": 1}}]}"#,
        ])
        #expect(message(folder.parse()) == "这个仓库是插件合集,没有单独的插件。选一个装:tools/a、tools/b。")
    }

    @Test func collectionFromSubdirectories() {
        let folder = FakeFolder(files: ["external_plugins/github/.mcp.json": "{}", "one/.claude-plugin/plugin.json": "{}"])
        #expect(message(folder.parse()) == "这个仓库是插件合集,没有单独的插件。选一个装:external_plugins/github、one。")
    }

    @Test func unreadableJSONNamesTheLine() throws {
        let text = try #require(message(manifest("{\n  \"name\": \"p\",\n  oops\n}")))
        #expect(text.hasPrefix("plugin.json 读不出(第 3 行附近:"))
        #expect(text.hasSuffix(")。"))
    }

    @Test func badName() {
        #expect(message(manifest(#"{"name": "My_Tool"}"#)) == "插件名「My_Tool」不能用:只能是小写字母、数字和连字符,最多 32 个字。")
        #expect(message(manifest(#"{"name": "\#(String(repeating: "a", count: 33))"}"#))?.contains("最多 32 个字") == true)
    }

    @Test(arguments: [
        (#""type": "number", "title": "t", "description": "d", "min": 9, "max": 1"#, "min 比 max 大"),
        (#""type": "date", "title": "t", "description": "d""#, "type 只能是 string、number、boolean、directory、file"),
        (#""type": "string", "description": "d""#, "缺 title"),
        (#""type": "string", "title": "t", "description": "d", "extra": 1"#, "有不认识的字段「extra」"),
        (#""type": "number", "title": "t", "description": "d", "default": "a""#, "default 和 type 对不上"),
        (#""type": "string", "title": "t", "description": "d", "min": 1"#, "只有 number 能写 min 和 max"),
        (#""type": "number", "title": "t", "description": "d", "multiple": true"#, "只有 string 能写 multiple"),
        (#""type": "string", "title": "t", "description": "d", "options": []"#, "options 要是一组不空的文字"),
    ])
    func badParameterDefinition(fields: String, reason: String) {
        let result = manifest(#"{"name": "p", "userConfig": {"interval": {"# + fields + "}}}")
        #expect(message(result) == "参数「interval」写错了:\(reason)。")
    }

    @Test func undefinedParameter() {
        #expect(message(services(#"{"command": "x", "env": {"T": "${user_config.token}"}}"#))
            == "清单里用了 ${user_config.token},但没有定义这个参数。")
    }

    @Test func unknownServiceField() {
        #expect(message(services(#"{"command": "x", "cwd": "/"}"#))
            == "services.watch 里有不认识的字段「cwd」,只能写 command、args、env、actions。")
    }

    @Test func badActions() {
        let schema = #""description": "d", "inputSchema": {"type": "object"}"#
        #expect(action(#""name": "rename file", "# + schema)
            == "services.watch 的动作「rename file」不能用:名字只能是字母、数字、下划线和连字符。")
        #expect(message(services(#"{"command": "x", "actions": [{"name": "a", \#(schema)}, {"name": "a", \#(schema)}]}"#))
            == "动作「a」写了两次。")
        #expect(action(#""name": "a", "description": "d", "inputSchema": {"type": "array"}"#) == "动作「a」的 inputSchema 不是对象。")
        #expect(action(#""name": "a", "permission": "yes", "# + schema) == "动作「a」的 permission 只能写 ask、deny 或 allow。")
        #expect(action(#""name": "a", "answers": 1, "# + schema) == "动作「a」的 answers 只能写 true 或 false。")
        #expect(action(#""name": "a", "title": "x", "# + schema)
            == "动作「a」里有不认识的字段「title」,只能写 name、description、inputSchema、permission、answers。")
    }

    @Test(arguments: ["../shared/server.js", "./a/../../b.json", "/etc/x.json"])
    func pathOutsidePlugin(path: String) {
        #expect(message(manifest(#"{"name": "p", "mcpServers": "\#(path)"}"#))
            == "「\(path)」指到插件目录外面了,不能装。")
        #expect(message(manifest(#"{"name": "p", "skills": "\#(path)"}"#))
            == "「\(path)」指到插件目录外面了,不能装。")
    }

    @Test func onlyUnsupportedContent() {
        let result = manifest(#"{"name": "p"}"#, extra: ["hooks/hooks.json": "{}", "commands/a.md": ""])
        #expect(message(result) == "这个插件里没有 Vela 能用的东西:只有 commands、hooks。")
        #expect(message(manifest(#"{"name": "p"}"#)) == "这个插件里没有 Vela 能用的东西。")
    }

    @Test(arguments: [
        (#"{"type": "sse", "url": "https://x"}"#, "服务「x」用的是 SSE 连接,Vela 只支持 HTTP 和本地进程。这个服务用不了。"),
        (#"{"type": "ws", "url": "wss://x"}"#, "服务「x」用的是 ws 连接,Vela 只支持 HTTP 和本地进程。这个服务用不了。"),
        (#"{"type": "http", "url": "https://x", "headersHelper": "a.sh"}"#,
         "服务「x」的请求头要跑一条命令来取(headersHelper),Vela 不支持。这个服务用不了。"),
    ])
    func unusableServer(entry: String, text: String) throws {
        // 只有这一个服务:整个插件装不了,说的是它为什么用不了
        #expect(message(manifest(#"{"name": "p", "mcpServers": {"x": "# + entry + "}}")) == text)
        // 旁边还有能用的:照装,写在提示里
        let plugin = try parsed(manifest(#"{"name": "p", "mcpServers": {"ok": {"command": "y"}, "x": "# + entry + "}}"))
        #expect(plugin.servers.map(\.name) == ["ok"])
        #expect(plugin.notices == [text])
    }
}
