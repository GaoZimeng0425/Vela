import Foundation
import Testing
@testable import Plugins

struct PluginManifestTests {
    /// 设计第 i 节的例子
    private let folderWatch = """
    {
      "name": "folder-watch", "displayName": "文件夹", "version": "0.2.0", "description": "盯着一个文件夹",
      "userConfig": {
        "folder": { "type": "directory", "title": "文件夹", "description": "盯哪个", "required": true },
        "interval": { "type": "number", "title": "多久", "description": "秒", "default": 15, "min": 5, "max": 3600 }
      },
      "services": { "watch": {
        "command": "/usr/bin/python3", "args": ["-u", "${CLAUDE_PLUGIN_ROOT}/watch.py"],
        "env": { "WATCH_FOLDER": "${user_config.folder}" },
        "actions": [
          { "name": "rename_file", "description": "改名", "permission": "ask",
            "inputSchema": { "type": "object", "properties": { "name": { "type": "string" } }, "required": ["name"] } },
          { "name": "list_files", "description": "列出", "answers": true, "inputSchema": {} }
        ] } }
    }
    """

    @Test func servicesAndActions() throws {
        let plugin = try parsed(manifest(folderWatch))
        #expect(plugin.name == "folder-watch")
        #expect(plugin.title == "文件夹")
        let service = try #require(plugin.services.first)
        #expect(service.name == "watch")
        #expect(service.command == "/usr/bin/python3")
        #expect(service.arguments == ["-u", "${CLAUDE_PLUGIN_ROOT}/watch.py"])
        #expect(service.environment == ["WATCH_FOLDER": "${user_config.folder}"])
        #expect(service.actions.map(\.name) == ["rename_file", "list_files"])
        #expect(service.actions.map(\.answers) == [false, true])
        #expect(service.actions.map(\.suggested) == [.ask, nil])
        #expect(String(decoding: service.actions[1].inputSchema, as: UTF8.self) == #"{"properties":{},"type":"object"}"#)
        #expect(String(decoding: service.actions[0].inputSchema, as: UTF8.self)
            == #"{"properties":{"name":{"type":"string"}},"required":["name"],"type":"object"}"#)
        #expect(plugin.parameters.map(\.key) == ["folder", "interval"])
    }

    @Test func velaManifestWinsAndIsNotMerged() throws {
        let plugin = try parsed(FakeFolder(files: [
            ".vela-plugin/plugin.json": #"{"name": "from-vela", "services": {"a": {"command": "x"}}}"#,
            manifestPath: #"{"name": "from-claude", "version": "9", "services": {"b": {"command": "y"}}}"#,
        ]).parse())
        #expect(plugin.name == "from-vela")
        #expect(plugin.version == nil)
        #expect(plugin.services.map(\.name) == ["a"])
    }

    /// MCP 与 skill 进 agent loop,插件走 EventHub:只带这两样的装不了,带了什么说什么
    @Test(arguments: [
        ([".mcp.json": #"{"mcpServers": {"a": {"command": "x"}}}"#], "MCP"),
        ([manifestPath: #"{"name": "p", "mcpServers": {"a": {"command": "x"}}}"#], "MCP"),
        ([manifestPath: #"{"name": "p"}"#, "skills/a/SKILL.md": ""], "skill"),
        ([manifestPath: #"{"name": "p", "skills": "./more"}"#], "skill"),
        ([manifestPath: #"{"name": "p"}"#, ".mcp.json": "{}", "skills/a/SKILL.md": "", "commands/a.md": ""], "MCP 和 skill"),
    ])
    func onlyAgentConfigParts(files: [String: String], carried: String) {
        #expect(message(FakeFolder(files: files).parse()) == "它带的是 \(carried),不归插件管,到「Agent 配置」里加。")
    }

    @Test(arguments: [
        (#""mcpServers": {"a": {"command": "x"}}"#, "MCP"),
        (#""skills": "./more""#, "skill"),
        (#""mcpServers": "./a.json", "skills": "./more""#, "MCP 和 skill"),
    ])
    func servicesAlongsideAgentConfigPartsGetANote(extra: String, carried: String) throws {
        let plugin = try parsed(manifest(#"{"name": "p", "services": {"s": {"command": "x"}}, "# + extra + "}"))
        #expect(plugin.notices == ["它还带了 \(carried),不归插件管,要用到「Agent 配置」里加。"])
        #expect(plugin.services.map(\.name) == ["s"])
    }

    /// 不归插件管的不解析:写坏了、指到外面了也不挡装,里面的 ${变量} 不变成参数
    @Test func agentConfigPartsAreNotRead() throws {
        let plugin = try parsed(manifest(
            #"{"name": "p", "services": {"s": {"command": "x"}}, "mcpServers": "../x.json", "skills": 3}"#,
            extra: [".mcp.json": #"{"a": {"command": "${TOKEN}\u202E"}}"#]
        ))
        #expect(plugin.parameters.isEmpty)
    }

    @Test func unknownTopLevelFieldsAreIgnored() throws {
        let plugin = try parsed(manifest(#"{"name": "p", "whatever": {"x": 1}, "services": {"s": {"command": "x"}}}"#))
        #expect(plugin.services.count == 1 && plugin.notices.isEmpty)
    }

    @Test func unsupportedPartsAreListed() throws {
        let plugin = try parsed(manifest(
            #"""
            {"name": "p", "agents": "./a.md", "experimental": {"monitors": "./m.json"},
             "channels": [{"server": "a", "userConfig": {"bot": {"type": "string", "title": "t", "description": "d"}}}],
             "services": {"s": {"command": "x"}}}
            """#,
            extra: ["hooks/hooks.json": "{}", ".lsp.json": "{}", "output-styles/x.md": ""]
        ))
        #expect(plugin.unsupported == ["agents", "channels", "hooks", "lspServers", "monitors", "outputStyles"])
        #expect(plugin.parameters.map(\.key) == ["bot"])
    }

    @Test func undeclaredVariablesBecomeParameters() throws {
        let plugin = try parsed(manifest(#"""
        {"name": "p", "services": {"s": {"command": "${TOOL_HOME}/bin", "args": ["${PORT:-80}", "${HOME}"],
          "env": {"A": "${CLAUDE_PLUGIN_DATA}"}}}}
        """#))
        #expect(plugin.parameters.map(\.key) == ["PORT", "TOOL_HOME"])
        #expect(plugin.parameters.map(\.required) == [false, true])
        #expect(plugin.parameters.map(\.sensitive) == [true, true])
        #expect(plugin.parameters.first?.defaultValue == .string("80"))
    }
}
