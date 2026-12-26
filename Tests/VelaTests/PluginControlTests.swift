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

    @Test("认可之后命令变了:不启动、说明原因;看过之后又变了的,点打开不算数")
    func commandsChanged() async throws {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        try await repo.open("beta").get()
        try repo.plugin("beta", env: #"{"A":"1"}"#)
        let summary = try #require(await repo.mounting.reload())
        #expect(summary.contains("beta 没启动:要跑的命令变了"), "\(summary)")
        #expect(repo.pids("beta").isEmpty)
        let info = try await repo.info("beta")
        #expect(info.review == .commandsChanged && info.enabled)
        #expect(info.commands.first?.hasPrefix("A=1 ") == true)
        #expect(await repo.mounting.setEnabled(true, plugin: "beta").problem.contains("先打开看一眼"))
        try repo.plugin("beta", env: #"{"A":"2"}"#)
        let late = await repo.mounting.save(PluginEdit(values: [:], agents: ["main"], approvesAndEnables: true),
                                            plugin: "beta")
        #expect(late.problem.contains("刚变了"))
        #expect(repo.pids("beta").isEmpty)
        try await repo.open("beta").get()
        #expect(repo.pids("beta").count == 1)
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
