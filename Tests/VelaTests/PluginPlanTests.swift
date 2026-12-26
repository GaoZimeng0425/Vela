import Foundation
import Plugins
import Testing
import TestTempRoot
@testable import Vela

@Suite("PluginPlan:装着的插件该怎么办")
struct PluginPlanTests {
    private func plan(manifest: String, state: String) async throws -> PluginPlan {
        let base = TestTempRoot.url.appendingPathComponent("plugin-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let code = base.appendingPathComponent("code/p")
        let root = base.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: code.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("p"), withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: code.appendingPathComponent(".claude-plugin/plugin.json"))
        let record = #"{"version":1,"source":{"kind":"folder","path":"\#(code.path)"},\#(state)}"#
        try Data(record.utf8).write(to: root.appendingPathComponent("p/state.json"))
        let plugin = try #require(await PluginStore(root: root).installed().first)
        return PluginPlan.make(plugin, system: ["HOME": "/h"])
    }

    private let service = #""services":{"s":{"command":"run","args":["${user_config.token}"],"actions":[{"name":"reply","description":"d","permission":"ask","inputSchema":{"type":"object"}},{"name":"list","description":"d","inputSchema":{"type":"object"}}]}}"#

    private var manifest: String {
        #"{"name":"p","userConfig":{"token":{"type":"string","title":"t","description":"d","required":true,"sensitive":true}},\#(service)}"#
    }

    @Test("填齐了:代入真值,密钥交出去盯着,做不到的写进说明")
    func ready() async throws {
        let plan = try await plan(manifest: manifest, state: #""enabled":true,"values":{"token":"abc123XYZ789"}"#)
        guard case .ready(let specs) = plan.verdict else {
            Issue.record("\(plan.verdict)")
            return
        }
        #expect(specs.first?.arguments == ["abc123XYZ789"])
        #expect(plan.secrets == ["abc123XYZ789"])
        #expect(plan.notes.first?.contains("reply 要每次都问") == true && plan.notes.count == 1)
        #expect(plan.line("p", state: .connected(services: 1)).hasPrefix("p 已接入(reply"))
    }

    @Test("没开、缺参数、钥匙串记号、手写 permissions、只有 mcpServers:都不起")
    func notStarted() async throws {
        #expect(try await plan(manifest: manifest, state: #""enabled":false,"values":{}"#).verdict == .off)
        #expect(try await plan(manifest: manifest, state: #""enabled":true,"values":{}"#).verdict == .needsConfig(["token"]))
        let keychain = try await plan(manifest: manifest, state: #""enabled":true,"values":{"token":"${keychain}"}"#)
        #expect(keychain.line("p", state: nil).contains("钥匙串"))
        let permissions = try await plan(manifest: manifest, state: #""enabled":true,"values":{},"permissions":{}"#)
        #expect(permissions.line("p", state: nil).contains("permissions"))
        let mcpOnly = try await plan(manifest: #"{"name":"p","mcpServers":{"a":{"command":"x"}}}"#,
                                     state: #""enabled":true,"values":{}"#)
        #expect(mcpOnly.line("p", state: nil).contains("这一版还不接"))
    }
}
