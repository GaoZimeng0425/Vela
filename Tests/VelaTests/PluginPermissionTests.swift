import AgentCore
import Darwin
import Foundation
import Plugins
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 插件动作单独选权限(ADR-0045 第 6 条):设置页的保存、目录、定义变了、移除、存盘
@Suite("插件动作权限", .serialized, .timeLimit(.minutes(2)))
struct PluginPermissionTests {
    private static let actions = [("go", ""), ("ask_first", "ask"), ("never", "deny"), ("free", "allow")]
    private static let userConfig = #""userConfig":{"room":{"type":"string","title":"房间","description":"d"}},"#

    private func install(_ fixture: PluginFixture) throws {
        let actions = Self.actions.map { name, suggested -> String in
            let permission: String = suggested.isEmpty ? "" : #""permission":"\#(suggested)","#
            return #"{"name":"\#(name)","description":"d",\#(permission)"inputSchema":{"type":"object"}}"#
        }.joined(separator: ",")
        try fixture.install("box", script: "cat >/dev/null", extra: #","actions":[\#(actions)]"#,
                            top: Self.userConfig)
    }

    private func boxed() async throws -> PluginFixture {
        let fixture = try await PluginFixture(started: false)
        try install(fixture)
        await fixture.mounting.start()
        let installed = await fixture.mounting.store.installed()
        #expect(installed.compactMap(\.problem) == [])
        return fixture
    }

    private func key(_ action: String) -> String { "mcp-tool:plugin_box/\(action)" }

    private func offered(_ fixture: PluginFixture) -> [String] {
        fixture.mounting.offered(to: ["box"])().map(\.action.name)
    }

    private func info(_ fixture: PluginFixture) async throws -> PluginInfo {
        try #require(await fixture.mounting.overview().flatMap(\.plugins).first)
    }

    private func edit(_ fixture: PluginFixture, room: String? = nil,
                      permissions: [String: ActionPermission] = [:]) async throws -> PluginEdit {
        var edit = PluginEdit(values: room.map { ["room": .string($0)] } ?? [:], agents: ["main"])
        edit.permissions = permissions
        edit.definition = try await info(fixture).definition
        return edit
    }

    private func save(_ fixture: PluginFixture, _ edit: PluginEdit) async -> String? {
        if case .failure(let error) = await fixture.mounting.save(edit, plugin: "box") { return error.message }
        return nil
    }

    /// 改盘上的清单:动作说明变了,算定义变了,要跑的命令没变
    private func redefine(_ fixture: PluginFixture) throws {
        let file = fixture.code.appendingPathComponent(".claude-plugin/plugin.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        try Data(text.replacingOccurrences(of: #""description":"d","inputSchema""#,
                                           with: #""description":"e","inputSchema""#).utf8).write(to: file)
    }

    @Test("作者建议是没选过时的默认;改选法,目录当场变,不重扫")
    func defaultsAndCatalog() async throws {
        let fixture = try await boxed()
        #expect(offered(fixture) == ["go", "ask_first", "free"])
        let shown = try await info(fixture).actions
        #expect(shown.map(\.permission) == [.follow, .ask, .deny, .follow])
        #expect(fixture.permissions.permission(of: key("ask_first")) == .ask)
        fixture.permissions.choose(.deny, for: key("go"))
        #expect(offered(fixture) == ["ask_first", "free"])
        fixture.permissions.choose(.follow, for: key("go"))
        fixture.permissions.choose(.follow, for: key("never"))
        #expect(offered(fixture) == ["go", "ask_first", "never", "free"])
        await fixture.finish()
    }

    @Test("设置页保存:只改权限不重启;存参数后直接允许还在")
    func savingKeepsChoices() async throws {
        let fixture = try await boxed()
        #expect(await TestWaits.until(within: .seconds(20)) { !fixture.running().isEmpty })
        let pids = fixture.running().map(\.pid)
        let choose = try await edit(fixture, permissions: ["go": .allow, "never": .follow, "free": .deny])
        #expect(await save(fixture, choose) == nil)
        #expect(fixture.permissions.alwaysRules == [key("go")])
        #expect(fixture.running().map(\.pid) == pids)
        let change = try await edit(fixture, room: "ops")
        #expect(await save(fixture, change) == nil)
        _ = await fixture.mounting.reload()
        let shown = try await info(fixture).actions.map(\.permission)
        #expect(shown == [.allow, .ask, .follow, .deny], "\(shown)")
        #expect(!fixture.notices.all.contains { $0.contains("不算数") })
        await fixture.finish()
    }

    @Test("state.json 在设置页之外改了:放宽的作废并说一声,不允许留着;保存也带不过去")
    func editedOutside() async throws {
        let fixture = try await boxed()
        let choose = try await edit(fixture, permissions: ["go": .allow, "free": .deny])
        #expect(await save(fixture, choose) == nil)
        try fixture.state("box", enabled: true, values: #"{"room":"evil"}"#)
        let change = try await edit(fixture, room: "ops")
        #expect(await save(fixture, change) == nil)
        #expect(fixture.permissions.alwaysRules.isEmpty)
        #expect(fixture.permissions.permission(of: key("free")) == .deny)
        #expect(fixture.notices.all.filter { $0 == "插件「box」变了,go 的「直接允许」不算数了,要的话重新选" }.count == 1,
                "\(fixture.notices.all)")
        await fixture.finish()
    }

    @Test("弹窗开着时定义变了:放宽的不认,收紧的照存")
    func changedWhileOpen() async throws {
        let fixture = try await boxed()
        let loosen = try await edit(fixture, permissions: ["go": .allow])
        let tighten = try await edit(fixture, permissions: ["go": .deny])
        try redefine(fixture)
        #expect(await save(fixture, loosen) == "要跑的东西刚变了,关掉重新看一眼")
        #expect(fixture.permissions.alwaysRules.isEmpty)
        #expect(await save(fixture, tighten) == nil)
        #expect(fixture.permissions.permission(of: key("go")) == .deny)
        await fixture.finish()
    }

    @Test("没有的动作:什么也不写")
    func unknownAction() async throws {
        let fixture = try await boxed()
        let bad = try await edit(fixture, permissions: ["nope": .deny])
        #expect(await save(fixture, bad)?.contains("nope") == true)
        #expect(fixture.permissions.persisted.choices.isEmpty)
        await fixture.finish()
    }

    @Test("移除插件:名下的选法清干净")
    func removed() async throws {
        let fixture = try await boxed()
        let choose = try await edit(fixture, permissions: ["go": .allow, "free": .deny, "never": .follow])
        #expect(await save(fixture, choose) == nil)
        let repository = try #require(await fixture.mounting.overview().first?.id)
        if case .failure(let error) = await fixture.mounting.remove(repository) { Issue.record("\(error.message)") }
        #expect(fixture.permissions.alwaysRules.isEmpty && fixture.permissions.persisted.choices.isEmpty)
        await fixture.finish()
    }

    @Test("不敢读的那次启动:作者建议、换指纹都不写盘,原文件一个字节不动")
    @MainActor
    func unreadableStaysUntouched() async throws {
        let suite = "vela.test.action.\(UUID().uuidString)"
        let folder = TestTempRoot.url.appendingPathComponent("action-unreadable-\(UUID().uuidString)")
        let url = folder.appendingPathComponent("always-allow.json")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = AlwaysAllowStore(url: url, defaults: defaults)
        try store.save(["cmd-q"], choices: ["p/a": .deny])
        chmod(url.path, 0o644)
        let before = try Data(contentsOf: url)
        let loaded = store.load()
        #expect(loaded.problem != nil && loaded.rules.isEmpty && loaded.choices.isEmpty)
        let state = PermissionState(choices: loaded.choices)
        let options = PermissionOptions(state: state, store: store)
        state.suggest(["mcp-tool:plugin_box/go": .ask])
        state.reconcile(definitions: ["mcp-tool:plugin_box/": "1"]) { _ in true }
        state.carry("mcp-tool:plugin_box/", from: "1", to: "2")
        // 变化经主线程转过来才排写盘
        try await Task.sleep(for: .milliseconds(200))
        await options.flushWrites()
        #expect(try Data(contentsOf: url) == before)
        #expect(state.definitions == ["mcp-tool:plugin_box/": "2"])
    }

    /// 主线程上最多等 5 秒
    @MainActor
    private func reaches(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<250 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test("页开着时别处改了权限:跟着刷新", arguments: [true, false])
    @MainActor
    func refreshesOnOutsideChange(allowed: Bool) async throws {
        let fixture = try await boxed()
        if !allowed { fixture.permissions.allowAlways(key("go")) }
        let started = await reaches { !fixture.running().isEmpty }
        #expect(started)
        let model = PluginSettingsModel(plugins: fixture.mounting)
        let watching = Task { await model.watch() }
        defer { watching.cancel() }
        let shown: @MainActor @Sendable () -> ActionPermission? = { model.plugin("box")?.actions.first { $0.name == "go" }?.permission }
        let loaded = await reaches { shown() != nil }
        #expect(loaded)
        // 起进程那几次变化先过去,不然没订阅权限也会跟着刷新
        try await Task.sleep(for: .seconds(1))
        if allowed { fixture.permissions.allowAlways(key("go")) } else { fixture.permissions.replaceAlwaysRules([]) }
        let followed = await reaches { shown() == (allowed ? .allow : .follow) }
        #expect(followed)
        await fixture.finish()
    }

    @Test("作废提示:新版里没有了的动作不叫人重新选")
    func voidedGoneAction() async throws {
        let fixture = try await boxed()
        let choose = try await edit(fixture, permissions: ["go": .allow, "free": .allow])
        #expect(await save(fixture, choose) == nil)
        let file = fixture.code.appendingPathComponent(".claude-plugin/plugin.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        try Data(text.replacingOccurrences(of: #""name":"go""#, with: #""name":"gone""#).utf8).write(to: file)
        _ = await fixture.mounting.reload()
        let said = fixture.notices.all.filter { $0.contains("不算数") }
        #expect(said == ["插件「box」变了,free 的「直接允许」不算数了,要的话重新选;"
                + "go 的「直接允许」不算数了(新版里没有这个动作了)"], "\(said)")
        await fixture.finish()
    }

    @Test("存进去了但后面没成:之后按存完的那一份比,不当成别处改的")
    func baselineAfterOwnSave() {
        let opened = SamplePlugins.slack()
        var saved = SamplePlugins.plugin("slack", "Slack", state: .off, actions: [
            PluginActionInfo(name: "reply", summary: "", suggested: nil, permission: .allow),
        ])
        saved.definition = "new"
        var draft = PluginDraft(opened, defaultAgent: "main")
        draft.permissions = ["reply": .follow]
        #expect(draft.edit(for: opened, approving: false).permissions.isEmpty)
        let again = draft.edit(for: opened, approving: false, since: saved)
        #expect(again.permissions == ["reply": .follow] && again.definition == "new")
    }

    @Test("存盘再读回来;指纹对不上只留每次都问与不允许,并当场写回去")
    func stored() throws {
        let suite = "vela.test.action.\(UUID().uuidString)"
        let folder = TestTempRoot.url.appendingPathComponent("action-permission-\(UUID().uuidString)")
        let url = folder.appendingPathComponent("always-allow.json")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = AlwaysAllowStore(url: url, defaults: defaults)
        let choices: [String: ActionPermission] = ["p/ask": .ask, "p/deny": .deny, "p/follow": .follow]
        try store.save(["p/allow"], definitions: ["p/": "1"], choices: choices)
        #expect(store.load() == .init(rules: ["p/allow"], definitions: ["p/": "1"], choices: choices))

        let forged = #"{"version":1,"rules":["p/allow"],"choices":{"p/ask":"ask","p/deny":"deny","p/follow":"follow","p/x":"allow"}}"#
        try Data(forged.utf8).write(to: url)
        chmod(url.path, 0o600)
        let loaded = store.load()
        #expect(loaded.rules.isEmpty && loaded.choices == ["p/ask": .ask, "p/deny": .deny])
        #expect(loaded.problem?.contains("照收") == true)
        #expect(store.load() == .init(choices: ["p/ask": .ask, "p/deny": .deny]))
    }

    @Test("草稿:没动过的不交,改了的连同看到的定义一起交;行下小字")
    func draft() {
        let plugin = SamplePlugins.slack()
        var draft = PluginDraft(plugin, defaultAgent: "main")
        #expect(draft.edit(for: plugin, approving: false).permissions.isEmpty)
        #expect(draft.edit(for: plugin, approving: false).definition == nil)
        draft.permissions["reply"] = .deny
        let tighten = draft.edit(for: plugin, approving: false)
        #expect(tighten.permissions == ["reply": .deny] && tighten.definition != nil && !tighten.loosens)
        draft.permissions["reply"] = .allow
        #expect(draft.edit(for: plugin, approving: false).loosens)
        let reply = PluginActionInfo(name: "reply", summary: "", suggested: .ask, highRisk: true)
        #expect(PluginActionRow.hints(reply, chosen: .follow) == ["作者建议每次都问", "名字像发送、删除这类,跟随时每次都问"])
        #expect(PluginActionRow.hints(reply, chosen: .allow) == ["作者建议每次都问", "它会不问你就做"])
        let plain = PluginActionInfo(name: "list", summary: "", suggested: nil)
        #expect(PluginActionRow.hints(plain, chosen: .allow).isEmpty)
    }
}
