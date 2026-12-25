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
            ".vela-plugin/plugin.json": #"{"name": "from-vela", "mcpServers": {"a": {"command": "x"}}}"#,
            manifestPath: #"{"name": "from-claude", "version": "9", "mcpServers": {"b": {"command": "y"}}}"#,
        ]).parse())
        #expect(plugin.name == "from-vela")
        #expect(plugin.version == nil)
        #expect(plugin.servers.map(\.name) == ["a"])
    }

    @Test func onlyMCPFileTakesFolderName() throws {
        let plugin = try parsed(FakeFolder(files: [".mcp.json": #"{"mcpServers": {"a": {"command": "x"}}}"#]).parse("my-tool"))
        #expect(plugin.name == "my-tool")
        #expect(plugin.title == "my-tool")
    }

    @Test func laterServerDefinitionsWin() throws {
        let plugin = try parsed(manifest(
            #"{"name": "p", "mcpServers": ["./extra.json", {"a": {"command": "inline"}}]}"#,
            extra: [".mcp.json": #"{"a": {"command": "root"}, "b": {"command": "root"}}"#,
                    "extra.json": #"{"mcpServers": {"b": {"command": "extra"}}}"#]
        ))
        #expect(plugin.servers.map(\.name) == ["a", "b"])
        #expect(plugin.servers.map(\.transport) == [
            .stdio(command: "inline", arguments: [], environment: [:]),
            .stdio(command: "extra", arguments: [], environment: [:]),
        ])
    }

    @Test func unknownTopLevelFieldsAreIgnored() throws {
        let plugin = try parsed(manifest(#"{"name": "p", "whatever": {"x": 1}, "mcpServers": {"a": {"command": "x", "timeout": 3}}}"#))
        #expect(plugin.servers.count == 1)
    }

    @Test func unsupportedPartsAreListed() throws {
        let plugin = try parsed(manifest(
            #"""
            {"name": "p", "agents": "./a.md", "experimental": {"monitors": "./m.json"},
             "channels": [{"server": "a", "userConfig": {"bot": {"type": "string", "title": "t", "description": "d"}}}],
             "mcpServers": ["./bundle.mcpb", {"a": {"command": "x"}}]}
            """#,
            extra: ["hooks/hooks.json": "{}", ".lsp.json": "{}", "output-styles/x.md": ""]
        ))
        #expect(plugin.unsupported == [".mcpb", "agents", "channels", "hooks", "lspServers", "monitors", "outputStyles"])
        #expect(plugin.parameters.map(\.key) == ["bot"])
    }

    @Test func skillsAddToDefaultDirectory() throws {
        let plugin = try parsed(manifest(
            #"{"name": "p", "skills": ["./more", "./single"]}"#,
            extra: ["skills/a/SKILL.md": "", "skills/notes.md": "", "more/b/SKILL.md": "", "single/SKILL.md": ""]
        ))
        #expect(plugin.skills == ["skills/a", "more/b", "single"])
    }

    @Test func undeclaredVariablesBecomeParameters() throws {
        let plugin = try parsed(manifest(#"""
        {"name": "p", "services": {"s": {"command": "${TOOL_HOME}/bin", "args": ["${PORT:-80}", "${HOME}"],
          "env": {"A": "${CLAUDE_PLUGIN_DATA}"}}}}
        """#))
        #expect(plugin.parameters.map(\.key) == ["PORT", "TOOL_HOME"])
        #expect(plugin.parameters.map(\.required) == [false, true])
        #expect(plugin.parameters.map(\.sensitive) == [false, true])
        #expect(plugin.parameters.first?.defaultValue == .string("80"))
    }
}
