import Foundation
import Testing
@testable import AgentCore
@testable import Vela

@Suite("插件动作的「始终允许」:开关不撤,定义变了、移除了才撤", .serialized, .timeLimit(.minutes(2)))
struct PluginConsentTests {
    private let beta = "mcp-tool:plugin_beta/go"
    private let others: Set<String> = ["mcp-tool:plugin_alpha/go", "mcp-tool:a/b", "script"]

    private func running() async throws -> PluginRepositoryFixture {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        try await repo.open("beta").get()
        repo.fixture.permissions.replaceAlwaysRules(others.union([beta]))
        return repo
    }

    @Test("关、开、重启、没变的 /reload 都留着;/reload 扫完告诉设置页")
    func kept() async throws {
        let repo = try await running()
        var changes = repo.mounting.changes().makeAsyncIterator()
        let steps: [(String, () async throws -> Void)] = [
            ("关", { try await repo.mounting.setEnabled(false, plugin: "beta").get() }),
            ("开", { try await repo.mounting.setEnabled(true, plugin: "beta").get() }),
            ("重启", { await repo.mounting.restart("beta") }),
            ("/reload", { _ = await repo.mounting.reload() }),
        ]
        for (step, act) in steps {
            try await act()
            #expect(await changes.next() != nil, "\(step)")
            #expect(repo.fixture.permissions.alwaysRules == others.union([beta]), "\(step)")
        }
        await repo.fixture.finish()
    }

    @Test("动作的定义变了、移除了:撤,只撤这一个插件的")
    func revoked() async throws {
        let repo = try await running()
        try repo.plugin("beta", actions: #"[{"name":"go","description":"d","inputSchema":{"type":"object"}}]"#)
        _ = await repo.mounting.reload()
        #expect(repo.fixture.permissions.alwaysRules == others)
        repo.fixture.permissions.allowAlways(beta)
        try await repo.mounting.remove(repo.id).get()
        #expect(repo.fixture.permissions.alwaysRules == ["mcp-tool:a/b", "script"])
        await repo.fixture.finish()
    }

    @Test("只改了参数的默认值:要重新看命令,同意也撤")
    func defaultChanged() async throws {
        let repo = try await PluginRepositoryFixture()
        let write = { (address: String) in
            let parameter = #""userConfig":{"url":{"type":"string","title":"t","description":"d","default":"\#(address)"}},"#
            try repo.plugin("beta", top: parameter, env: #"{"URL":"${user_config.url}"}"#)
        }
        try write("a")
        try await repo.add()
        try await repo.open("beta").get()
        repo.fixture.permissions.replaceAlwaysRules(others.union([beta]))
        try write("b")
        _ = await repo.mounting.reload()
        #expect(try await repo.info("beta").review == .commandsChanged)
        #expect(repo.fixture.permissions.alwaysRules == others)
        await repo.fixture.finish()
    }
}
