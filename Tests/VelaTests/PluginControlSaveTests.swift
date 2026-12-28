import Foundation
import Plugins
import Testing
import TestWaits
@testable import Vela

@Suite("设置页的动作:保存参数、给谁用、移除仓库", .serialized, .timeLimit(.minutes(2)))
struct PluginControlSaveTests {
    private func added() async throws -> PluginRepositoryFixture {
        let repo = try await PluginRepositoryFixture()
        try await repo.add()
        return repo
    }

    @Test("敏感参数进钥匙串,state.json 只有记号;换值重起,清空删掉")
    func secrets() async throws {
        let repo = try await added()
        try await repo.open("alpha", secrets: ["token": "horse-battery-7"]).get()
        #expect(repo.stored() == "horse-battery-7")
        #expect(try repo.state("alpha").contains("${keychain}") && !repo.state("alpha").contains("horse"))
        let info = try await repo.info("alpha")
        #expect(info.stored == ["token"] && info.values["token"] == nil)
        #expect(await TestWaits.until(within: .seconds(20)) { repo.fixture.output("key", of: "alpha") == "horse-battery-7\n" })
        // 没动过的敏感参数留着
        try await repo.mounting.save(PluginEdit(values: ["room": .string("ops")], reportInstruction: "只说要紧的",
                                                agents: ["main"]), plugin: "alpha").get()
        let after = try await repo.info("alpha")
        #expect(repo.stored() == "horse-battery-7" && after.values["room"] == .string("ops"))
        #expect(after.reportInstruction == "只说要紧的")
        try await repo.mounting.save(PluginEdit(values: [:], cleared: ["token"], agents: ["main"]), plugin: "alpha").get()
        #expect(repo.stored() == nil)
        #expect(try await repo.info("alpha").stored.isEmpty)
        await repo.fixture.finish()
    }

    @Test("手写在 state.json 里的明文,保存时搬进钥匙串")
    func plaintext() async throws {
        let repo = try await added()
        try await PluginStore(root: repo.fixture.root).setValues(["token": .string("plain-token-9")], for: "alpha")
        try await repo.mounting.save(PluginEdit(values: [:], agents: []), plugin: "alpha").get()
        #expect(repo.stored() == "plain-token-9")
        #expect(try !repo.state("alpha").contains("plain-token-9"))
        await repo.fixture.finish()
    }

    @Test("记号还在、钥匙串里没了:保存时当没填过,必填的照旧报缺;读不出来的不动", arguments: [false, true])
    func lostSecret(required: Bool) async throws {
        let repo = try await added()
        let flag = required ? #","required":true"# : ""
        let config = #""userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true\#(flag)}},"#
        try repo.plugin("beta", top: config)
        let store = PluginStore(root: repo.fixture.root)
        try await store.setValues(["token": .string("${keychain}")], for: "beta")
        repo.fixture.keychain.readFailure = errSecInteractionNotAllowed
        try await repo.mounting.save(PluginEdit(values: [:], agents: []), plugin: "beta").get()
        #expect(try repo.state("beta").contains("${keychain}"))
        repo.fixture.keychain.readFailure = nil
        _ = try await repo.open("beta")
        #expect(try !repo.state("beta").contains("${keychain}"))
        let state = try await repo.info("beta").state
        #expect((state == .needsConfig(missing: ["token"])) == required, "\(state)")
        #expect(repo.pids("beta").isEmpty == required)
        await repo.fixture.finish()
    }

    @Test("填得不对、没有的参数、没有的 agent:什么也不写", arguments: [
        PluginEdit(values: ["nope": .string("1")], agents: []),
        PluginEdit(values: ["token": .string("x")], agents: []),
        PluginEdit(values: [:], secrets: ["room": "x"], agents: []),
        PluginEdit(values: ["room": .string("${keychain}")], agents: []),
        PluginEdit(values: [:], secrets: ["token": ""], agents: []),
        PluginEdit(values: [:], secrets: ["token": "abcdefgh"], agents: ["ghost"]),
    ])
    func refused(edit: PluginEdit) async throws {
        let repo = try await added()
        let before = try repo.state("alpha")
        #expect(await !repo.mounting.save(edit, plugin: "alpha").problem.isEmpty)
        #expect(try repo.state("alpha") == before && repo.stored() == nil)
        await repo.fixture.finish()
    }

    @Test("钥匙串存不进、state.json 写不了:两边都是原样")
    func rollback() async throws {
        let repo = try await added()
        try await repo.open("alpha", secrets: ["token": "first-value-1"]).get()
        let before = try repo.state("alpha")
        let edit = PluginEdit(values: ["room": .string("ops")], secrets: ["token": "second-value-2"], agents: ["main"])
        repo.fixture.keychain.writeFailure = errSecInteractionNotAllowed
        #expect(await repo.mounting.save(edit, plugin: "alpha").problem.contains("没存进钥匙串"))
        repo.fixture.keychain.writeFailure = nil
        #expect(try repo.state("alpha") == before && repo.stored() == "first-value-1")
        let folder = repo.fixture.root.appendingPathComponent("alpha").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: folder)
        let failed = await repo.mounting.save(edit, plugin: "alpha")
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: folder)
        #expect(!failed.problem.isEmpty)
        #expect(try repo.state("alpha") == before && repo.stored() == "first-value-1")
        await repo.fixture.finish()
    }

    @Test("给谁用:写进 agent 的配置,有工具名单的一并放行;取消时摘掉;改过叫一次重新加载")
    func agents() async throws {
        let repo = try await added()
        let reloads = PluginCollected<Int>()
        await repo.mounting.whenAgentsChange { reloads.add(1) }
        var draft = AgentProfileFile.Draft()
        draft.summary = "管信"
        draft.systemPrompt = "你管信"
        draft.tools = .only(["run_script"])
        try repo.fixture.agents.saveAgent(id: "mail", draft: draft)
        try await repo.open("beta", agents: ["main", "mail"]).get()
        let mail = try #require(repo.fixture.agents.readAgents().profiles.first { $0.id == "mail" })
        #expect(mail.plugins == ["beta"] && mail.toolNames == ["run_script", "send_event", "list_events"])
        #expect(try await repo.info("beta").agents == ["main", "mail"])
        #expect(reloads.all.count == 1)
        try await repo.mounting.save(PluginEdit(values: [:], agents: []), plugin: "beta").get()
        let after = try #require(repo.fixture.agents.readAgents().profiles.first { $0.id == "mail" })
        #expect(after.plugins.isEmpty && after.toolNames == ["run_script"])
        #expect(repo.fixture.agents.readAgents().main.plugins.isEmpty && reloads.all.count == 2)
        // 配置读不出的不覆盖
        try Data("坏".utf8).write(to: repo.fixture.agents.agentFileURL(id: "main"))
        let broken = await repo.mounting.save(PluginEdit(values: [:], agents: ["main"]), plugin: "beta")
        #expect(broken.problem.contains("main.json 读不出"), "\(broken.problem)")
        await repo.fixture.finish()
    }

    @Test("给谁用写到一半失败:写成的那几份照样重新加载")
    func halfAssigned() async throws {
        let repo = try await added()
        var draft = AgentProfileFile.Draft()
        draft.summary = "管信"
        draft.systemPrompt = "你管信"
        try repo.fixture.agents.saveAgent(id: "mail", draft: draft)
        let reloads = PluginCollected<Int>()
        await repo.mounting.whenAgentsChange { reloads.add(1) }
        let locked = repo.fixture.agents.agentFileURL(id: "mail").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked)
        let result = try await repo.open("beta", agents: ["main", "mail"])
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked)
        #expect(result.problem.contains("mail.json 没写成"), "\(result.problem)")
        #expect(repo.fixture.agents.readAgents().main.plugins == ["beta"] && reloads.all.count == 1)
        await repo.fixture.finish()
    }

    @Test("登记读不出的移除不了:说到访达里删哪个目录")
    func unreadableRecord() async throws {
        let repo = try await added()
        try Data("坏".utf8).write(to: repo.fixture.root.appendingPathComponent("beta/state.json"))
        let lonely = try #require(await repo.mounting.overview().first { $0.plugins.map(\.id) == ["beta"] })
        let result = await repo.mounting.remove(lonely.id)
        let folder = repo.fixture.root.appendingPathComponent("beta").path
        #expect(result.problem.hasPrefix("它的登记读不出,到访达里删掉 ") && result.problem.hasSuffix(folder), "\(result.problem)")
        #expect(FileManager.default.fileExists(atPath: folder))
        await repo.fixture.finish()
    }

    @Test("移除:钥匙串删不掉就留着并说明;删得掉的停进程、摘掉 agent、删密钥、挪走,仓库文件夹不动")
    func remove() async throws {
        let repo = try await added()
        try await repo.open("alpha", secrets: ["token": "horse-battery-7"]).get()
        try await repo.open("beta").get()
        repo.fixture.keychain.deleteFailure = errSecInteractionNotAllowed
        let failed = await repo.mounting.remove(repo.id)
        #expect(failed.problem.contains("没删掉") && failed.problem.contains("插件还留着"), "\(failed.problem)")
        #expect(repo.stored() == "horse-battery-7" && repo.fixture.running().isEmpty)
        #expect(try await repo.info("beta").enabled == false)
        repo.fixture.keychain.deleteFailure = nil
        try await repo.mounting.remove(repo.id).get()
        #expect(repo.stored() == nil)
        #expect(await repo.mounting.overview().isEmpty)
        #expect(repo.fixture.agents.readAgents().main.plugins.isEmpty)
        #expect(FileManager.default.fileExists(atPath: repo.fixture.base.appendingPathComponent("trash/alpha").path))
        #expect(FileManager.default.fileExists(atPath: repo.repository.appendingPathComponent("alpha/run.sh").path))
        #expect(await repo.mounting.remove(repo.id).problem.contains("没有添加过"))
        await repo.fixture.finish()
    }
}
