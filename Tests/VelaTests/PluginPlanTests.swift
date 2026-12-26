import Foundation
import Plugins
import Testing
import TestTempRoot
@testable import Vela

@Suite("PluginPlan:装着的插件该怎么办")
struct PluginPlanTests {
    private func plan(manifest: String, state: String, keychain: PluginKeychain = .init()) async throws -> PluginPlan {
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
        return PluginPlan.make(plugin, system: ["HOME": "/h"], keychain: keychain)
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

    @Test("钥匙串里取到的填进命令、交出去盯着;读不出来说读不出来;选填的存过却没有了也算缺")
    func keychain() async throws {
        let stored = #""enabled":true,"values":{"token":"${keychain}"}"#
        let found = try await plan(manifest: manifest, state: stored, keychain: .init(values: ["token": "abc123XYZ789"]))
        guard case .ready(let specs) = found.verdict else {
            Issue.record("\(found.verdict)")
            return
        }
        #expect(specs.first?.arguments == ["abc123XYZ789"] && found.secrets == ["abc123XYZ789"])
        let locked = try await plan(manifest: manifest, state: stored, keychain: .init(failure: "密钥读不出来:锁着"))
        #expect(locked.verdict == .blocked("密钥读不出来:锁着"))
        let optional = manifest.replacingOccurrences(of: #""required":true,"#, with: "")
        #expect(try await plan(manifest: optional, state: stored).verdict == .needsConfig(["token"]))
    }

    @Test("没开、缺参数、钥匙串记号、手写 permissions、只有 mcpServers:都不起")
    func notStarted() async throws {
        #expect(try await plan(manifest: manifest, state: #""enabled":false,"values":{}"#).verdict == .off)
        #expect(try await plan(manifest: manifest, state: #""enabled":true,"values":{}"#).verdict == .needsConfig(["token"]))
        let absent = try await plan(manifest: manifest, state: #""enabled":true,"values":{"token":"${keychain}"}"#)
        #expect(absent.verdict == .needsConfig(["token"]))
        let permissions = try await plan(manifest: manifest, state: #""enabled":true,"values":{},"permissions":{}"#)
        #expect(permissions.line("p", state: nil).contains("permissions"))
        let mcpOnly = try await plan(manifest: #"{"name":"p","mcpServers":{"a":{"command":"x"}}}"#,
                                     state: #""enabled":true,"values":{}"#)
        #expect(mcpOnly.verdict == .blocked(PluginPlan.nothingToRun))
    }
}
