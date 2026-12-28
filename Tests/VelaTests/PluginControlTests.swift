import Foundation
import Plugins
import Testing
import TestWaits
@testable import Vela

@Suite("设置页的动作:添加、打开、开关、重启、更新", .serialized, .timeLimit(.minutes(2)))
struct PluginControlTests {
    @Test("添加只登记:两个都关着、要看一眼,什么也不跑;再加一次、地址不对、文件夹不在都说原因")
    func add() async throws {
        let repo = try await PluginRepositoryFixture()
        var changes = repo.mounting.changes().makeAsyncIterator()
        let change = try await repo.mounting.add(repo.repository.path).get()
        #expect(change.id == repo.id && change.added == ["alpha", "beta"])
        #expect(await changes.next() != nil)
        let listed = await repo.mounting.overview()
        #expect(listed.map(\.id) == [repo.id] && listed.first?.title == "repo")
        let beta = try await repo.info("beta")
        #expect(!beta.enabled && beta.state == .off && beta.review == .firstOpen)
        #expect(beta.commands.first?.hasSuffix("run.sh") == true && beta.commands.first?.contains("/bin/sh") == true)
        #expect(repo.fixture.running().isEmpty)
        #expect(await repo.mounting.add(repo.repository.path).problem.contains("已经加过了"))
        #expect(await repo.mounting.add("https://example.com/x").problem.contains("只支持 github.com"))
        #expect(await repo.mounting.add(repo.repository.path + "-none").problem.contains("找不到文件夹"))
        await repo.fixture.finish()
    }

    @Test("没看过不能直接开;打开之后开关自由,重启换一个进程")
    func switching() async throws {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        #expect(await repo.mounting.setEnabled(true, plugin: "beta").problem.contains("先打开看一眼"))
        #expect(await repo.mounting.setEnabled(true, plugin: "ghost").problem.contains("没有装"))
        try await repo.open("beta").get()
        let first = try #require(repo.pids("beta").first)
        #expect(try await repo.info("beta").agents == ["main"])
        await repo.mounting.restart("beta")
        #expect(repo.pids("beta").count == 1 && repo.pids("beta").first != first)
        try await repo.mounting.setEnabled(false, plugin: "beta").get()
        #expect(repo.pids("beta").isEmpty)
        try await repo.mounting.setEnabled(true, plugin: "beta").get()
        #expect(repo.pids("beta").count == 1)
        await repo.fixture.finish()
    }

    @Test("认可之后命令变了:真的关上、提示一次;弹窗拿着旧的那一份,点打开不算数")
    func commandsChanged() async throws {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        try await repo.open("beta").get()
        try repo.plugin("beta", env: #"{"A":"1"}"#)
        _ = await repo.mounting.reload()
        _ = await repo.mounting.reload()
        #expect(repo.pids("beta").isEmpty)
        let seen = try await repo.info("beta")
        #expect(seen.review == .commandsChanged && !seen.enabled)
        #expect(seen.commands.first?.hasSuffix("\n环境变量 A=1") == true)
        #expect(repo.fixture.notices.all.filter { $0.contains("插件「beta」要跑的命令变了,先关上了") }.count == 1,
                "\(repo.fixture.notices.all)")
        #expect(await repo.mounting.setEnabled(true, plugin: "beta").problem.contains("先打开看一眼"))
        // 弹窗开着:清单又变了,列表也刷新过了
        try repo.plugin("beta", env: #"{"A":"2"}"#)
        #expect(try await repo.info("beta").fingerprint != seen.fingerprint)
        let late = await repo.mounting.save(PluginEdit(values: [:], agents: ["main"], approves: seen.fingerprint),
                                            plugin: "beta")
        #expect(late.problem.contains("刚变了"))
        #expect(repo.pids("beta").isEmpty)
        try await repo.open("beta").get()
        #expect(repo.pids("beta").count == 1)
        #expect(try await repo.info("beta").enabled)
        await repo.fixture.finish()
    }

    @Test("命令变了关上之后,作者改回原样也不自己跑起来")
    func changedBack() async throws {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        try await repo.open("beta").get()
        try repo.plugin("beta", env: #"{"A":"1"}"#)
        _ = await repo.mounting.reload()
        try repo.plugin("beta")
        _ = await repo.mounting.reload()
        let info = try await repo.info("beta")
        #expect(!info.enabled && info.review == nil && info.state == .off)
        #expect(repo.pids("beta").isEmpty)
        await repo.fixture.finish()
    }

    @Test("用不上的两种(什么都没有、只带 MCP 或 skill)记成用不上;清单写坏、文件夹不见了、正常的不算")
    func usable() async throws {
        let repo = try await PluginRepositoryFixture()
        let manifests = [
            "empty": #"{"name":"empty"}"#, "broken": #"{"name":"broken","services":1}"#,
            "tools": #"{"name":"tools","mcpServers":{"a":{"command":"x"}}}"#,
        ]
        for (name, manifest) in manifests {
            let folder = repo.repository.appendingPathComponent("\(name)/.claude-plugin")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(manifest.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        }
        try await repo.add()
        try FileManager.default.removeItem(at: repo.repository.appendingPathComponent("beta"))
        for (name, expected) in [("empty", false), ("tools", false), ("broken", true), ("beta", true), ("alpha", true)] {
            let info = try await repo.info(name)
            #expect(info.isUsable == expected, "\(name): \(info.problem ?? "")")
        }
        await repo.fixture.finish()
    }

    @Test("只带 MCP 或 skill 的开不了,说原因;有常驻服务又带这些的写一条说明")
    func nothingToRun() async throws {
        let repo = try await PluginRepositoryFixture()
        let folder = repo.repository.appendingPathComponent("tools/.claude-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let servers = #""mcpServers":{"a":{"command":"x"}}"#
        try Data(#"{"name":"tools",\#(servers)}"#.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        try repo.plugin("beta", top: servers + ",")
        try await repo.add()
        let info = try await repo.info("tools")
        let reason = PluginManifestError.nothingUsable(["mcpServers"]).message
        #expect(info.problem == reason && info.review == nil && info.state == .off)
        #expect(await repo.mounting.setEnabled(true, plugin: "tools").problem == reason)
        let approval = PluginEdit(values: [:], agents: ["main"], approves: info.fingerprint)
        #expect(await repo.mounting.save(approval, plugin: "tools").problem == reason)
        #expect(try !repo.state("tools").contains("approved"))
        let beta = try await repo.info("beta")
        #expect(beta.problem == nil && beta.notes == ["它还带了 MCP,不归插件管,要用到「Agent 配置」里加。"], "\(beta.notes)")
        await repo.fixture.finish()
    }

    @Test("更新:新出现的登记成关着,没有了的停掉、说明;没加过的仓库说原因")
    func update() async throws {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        try await repo.open("beta").get()
        try repo.plugin("gamma")
        try FileManager.default.removeItem(at: repo.repository.appendingPathComponent("beta"))
        let change = try await repo.mounting.update(repo.id).get()
        #expect(change.added == ["gamma"] && change.missing == ["beta"], "\(change)")
        #expect(repo.pids("beta").isEmpty)
        #expect(try await repo.info("beta").problem == "仓库里没有它了")
        #expect(await repo.mounting.setEnabled(true, plugin: "beta").problem == "仓库里没有它了")
        #expect(await repo.mounting.update(.github("a/b")).problem.contains("没有添加过"))
        await repo.fixture.finish()
    }
}
