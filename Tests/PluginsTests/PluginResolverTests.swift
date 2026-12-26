import Foundation
import Testing
@testable import Plugins

struct PluginResolverTests {
    private let source = #"""
    {"name": "p",
     "userConfig": {
       "token": {"type": "string", "title": "t", "description": "d", "required": true, "sensitive": true},
       "suffix": {"type": "string", "title": "t", "description": "d"},
       "interval": {"type": "number", "title": "t", "description": "d", "default": 15}},
     "services": {"s": {"command": "${CLAUDE_PLUGIN_ROOT}/run", "args": ["${user_config.interval}", "${MODE:-fast}", "$x ${ }"],
                        "env": {"TOKEN": "${user_config.token}", "SUFFIX": "${user_config.suffix}", "H": "${HOME}",
                                "P": "${CLAUDE_PROJECT_DIR}", "D": "${CLAUDE_PLUGIN_DATA}"}}},
     "mcpServers": {"m": {"type": "http", "url": "https://x/${user_config.interval}",
                          "headers": {"A": "Bearer ${user_config.token}", "B": "v ${user_config.suffix}"}}}}
    """#

    private func resolver(_ values: [String: PluginValue]) throws -> (PluginManifest, PluginResolver) {
        let plugin = try parsed(manifest(source))
        return (plugin, PluginResolver(parameters: plugin.parameters, values: values,
                                       root: URL(fileURLWithPath: "/p/code"), data: URL(fileURLWithPath: "/p/data"),
                                       system: ["HOME": "/home/u"]))
    }

    @Test func fillsProcess() throws {
        let (plugin, resolver) = try resolver(["token": .string("secret")])
        let service = resolver.resolve(plugin.services[0])
        #expect(service.command == "/p/code/run")
        #expect(service.arguments == ["15", "fast", "$x ${ }"])
        #expect(service.environment == [
            "TOKEN": "secret", "SUFFIX": "", "H": "/home/u", "P": "/home/u", "D": "/p/data",
            "CLAUDE_PLUGIN_ROOT": "/p/code", "CLAUDE_PLUGIN_DATA": "/p/data", "CLAUDE_PROJECT_DIR": "/home/u",
        ])
    }

    /// 值里带 ${…} 原样到达,不展开第二次
    @Test func valuesAreNotExpandedAgain() throws {
        let value = "${HOME} ${user_config.suffix} ${NOPE}"
        let (plugin, resolver) = try resolver(["token": .string(value), "MODE": .string("${HOME}")])
        let service = resolver.resolve(plugin.services[0])
        #expect(service.environment["TOKEN"] == value)
        #expect(service.arguments[1] == "${HOME}")
    }

    @Test func dropsHeadersWithUnfilledOptional() throws {
        let (plugin, resolver) = try resolver(["token": .string("s"), "interval": .number(30)])
        #expect(resolver.resolve(plugin.servers[0]).transport == .http(url: "https://x/30", headers: ["A": "Bearer s"]))
    }

    @Test func reportsMissingRequired() throws {
        #expect(try resolver([:]).1.missing == ["token"])
        #expect(try resolver(["token": .string("")]).1.missing == ["token"])
        #expect(try resolver(["token": .string("s")]).1.missing.isEmpty)
    }
}
