import Foundation
import Testing
@testable import AgentCore
@testable import Vela

@Suite("插件停掉、重起后,对它动作的「本次一直同意」不作数", .serialized, .timeLimit(.minutes(2)))
struct PluginConsentTests {
    private let beta = GateClass(key: "mcp-tool:plugin_beta/go", scope: "工具")
    /// 名字以 beta 开头的别的插件、MCP、脚本
    private let others = [GateClass(key: "mcp-tool:plugin_beta-2/go", scope: "工具"),
                          GateClass(key: "mcp-tool:a/b", scope: "工具"), GateClass(key: "script", scope: "普通命令")]

    private func running() async throws -> PluginRepositoryFixture {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        try await repo.open("beta").get()
        return repo
    }

    private func consent(_ repo: PluginRepositoryFixture) {
        repo.fixture.consents.current.remember([beta] + others, allowed: true)
    }

    private func keys(_ repo: PluginRepositoryFixture) -> Set<String> {
        Set(repo.fixture.consents.current.entries.map(\.key))
    }

    @Test("设置页关、开、重启、移除,/reload 重起:只清这一个插件的")
    func forgotten() async throws {
        let repo = try await running()
        let kept = Set(others.map(\.key))
        let steps: [(String, () async throws -> Void)] = [
            ("关", { try await repo.mounting.setEnabled(false, plugin: "beta").get() }),
            ("开", { try await repo.mounting.setEnabled(true, plugin: "beta").get() }),
            ("重启", { await repo.mounting.restart("beta") }),
            // 动作的定义不进指纹:不用重新认可,也就只有重起这一处清
            ("动作定义变了,/reload", {
                try repo.plugin("beta", actions: #"[{"name":"go","description":"d","inputSchema":{"type":"object"}}]"#)
                _ = await repo.mounting.reload()
            }),
            ("移除", { try await repo.mounting.remove(repo.id).get() }),
        ]
        for (step, act) in steps {
            consent(repo)
            try await act()
            #expect(keys(repo) == kept, "\(step):\(keys(repo))")
        }
        await repo.fixture.finish()
    }

    @Test("没停没重起的 /reload 不清;/reload 扫完告诉设置页")
    func unchanged() async throws {
        let repo = try await running()
        consent(repo)
        var changes = repo.mounting.changes().makeAsyncIterator()
        _ = await repo.mounting.reload()
        #expect(keys(repo).contains(beta.key))
        #expect(await changes.next() != nil)
        await repo.fixture.finish()
    }
}
