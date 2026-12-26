import Foundation
import Plugins
import Testing
@testable import Vela

/// 临时目录里的一个本机仓库,里面两个插件:`alpha` 有参数,`beta` 什么也不要
struct PluginRepositoryFixture {
    let fixture: PluginFixture
    let repository: URL
    var id: PluginRepositoryID { .folder(repository.path) }

    init() async throws {
        fixture = try await PluginFixture()
        repository = fixture.base.appendingPathComponent("repo")
        try plugin("alpha", top: Self.parameters, env: #"{"KEY":"${user_config.token}","ROOM":"${user_config.room}"}"#,
                   script: #"echo "$KEY" > "$CLAUDE_PLUGIN_DATA/key"; cat > /dev/null"#)
        try plugin("beta")
    }

    private static let parameters = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true},"#
        + #""room":{"type":"string","title":"r","description":"d"}},"#

    func plugin(_ name: String, top: String = "", env: String = "{}", script: String = "cat > /dev/null",
                actions: String = "[]") throws {
        let code = repository.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: code.appendingPathComponent(".claude-plugin"),
                                                withIntermediateDirectories: true)
        let service = #"{"command":"/bin/sh","args":["${CLAUDE_PLUGIN_ROOT}/run.sh"],"env":\#(env),"actions":\#(actions)}"#
        let manifest = #"{"name":"\#(name)",\#(top)"services":{"watch":\#(service)}}"#
        try Data(manifest.utf8).write(to: code.appendingPathComponent(".claude-plugin/plugin.json"))
        try Data(script.utf8).write(to: code.appendingPathComponent("run.sh"))
    }

    var mounting: PluginMounting { fixture.mounting }

    func add() async throws {
        _ = try await mounting.add(repository.path).get()
    }

    func info(_ name: String) async throws -> PluginInfo {
        try #require(await mounting.overview().flatMap(\.plugins).first { $0.id == name })
    }

    func state(_ name: String) throws -> String {
        try String(contentsOf: fixture.root.appendingPathComponent("\(name)/state.json"), encoding: .utf8)
    }

    /// 看一眼、点「打开」
    func open(_ name: String, secrets: [String: String] = [:], agents: [String] = ["main"]) async throws
        -> Result<Void, PluginControlError> {
        let info = try await info(name)
        return await mounting.save(PluginEdit(values: info.values, secrets: secrets, agents: agents,
                                              approves: info.fingerprint), plugin: name)
    }

    func stored(_ name: String = "alpha") -> String? {
        (try? fixture.keychain.data(forAccount: "plugin/\(name)/token")).flatMap { $0 }
            .map { String(decoding: $0, as: UTF8.self) }
    }

    func pids(_ name: String) -> [Int32] {
        fixture.running().filter { $0.plugin == name }.map(\.pid)
    }
}

extension Result where Failure == PluginControlError {
    var problem: String {
        if case .failure(let error) = self { error.message } else { "" }
    }
}
