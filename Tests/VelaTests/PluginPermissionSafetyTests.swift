import AgentCore
import Darwin
import Foundation
import Synchronization
import Testing
import TestTempRoot
@testable import Plugins
@testable import Vela

/// 动作权限的几条安全承诺:放宽的落不到没看过的动作上,收紧的只有用户能删,清单文件不被悄悄盖掉
@Suite("插件动作权限:安全", .serialized, .timeLimit(.minutes(3)))
struct PluginPermissionSafetyTests {
    private static let userConfig = #""userConfig":{"room":{"type":"string","title":"房间","description":"d"},"#
        + #""token":{"type":"string","title":"令牌","description":"d","sensitive":true}},"#

    private func install(_ fixture: PluginFixture) throws {
        let actions = [("go", ""), ("ask_first", "ask"), ("never", "deny")].map { name, suggested -> String in
            let permission: String = suggested.isEmpty ? "" : #""permission":"\#(suggested)","#
            return #"{"name":"\#(name)","description":"d",\#(permission)"inputSchema":{"type":"object"}}"#
        }.joined(separator: ",")
        try fixture.install("box", script: "cat >/dev/null", extra: #","actions":[\#(actions)]"#, top: Self.userConfig)
    }

    private func boxed(onAsk: @escaping @Sendable (Int, URL) -> Void = { _, _ in }) async throws -> PluginFixture {
        let fixture = try await PluginFixture(started: false, onAsk: onAsk)
        try install(fixture)
        await fixture.mounting.start()
        return fixture
    }

    private func key(_ action: String) -> String { "mcp-tool:plugin_box/\(action)" }

    private static func replace(_ code: URL, _ old: String, _ new: String) throws {
        let file = code.appendingPathComponent(".claude-plugin/plugin.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        try Data(text.replacingOccurrences(of: old, with: new).utf8).write(to: file)
    }

    private static func redescribe(_ code: URL, _ text: String) throws {
        try replace(code, #""name":"go","description":"d""#, #""name":"go","description":"\#(text)""#)
    }

    private func edit(_ fixture: PluginFixture, _ permissions: [String: ActionPermission] = [:],
                      token: String? = nil) async throws -> PluginEdit {
        var edit = PluginEdit(values: [:], agents: ["main"])
        if let token { edit.secrets = ["token": token] }
        edit.permissions = permissions
        edit.definition = try #require(await fixture.mounting.overview().flatMap(\.plugins).first).definition
        return edit
    }

    private func save(_ fixture: PluginFixture, _ edit: PluginEdit) async -> String? {
        if case .failure(let error) = await fixture.mounting.save(edit, plugin: "box") { return error.message }
        return nil
    }

    private func summary(_ fixture: PluginFixture) -> String? {
        fixture.mounting.offered(to: ["box"])().first { $0.action.name == "go" }?.action.summary
    }

    @Test("保存被拒后,旧动作的卡上点始终允许,带不到新定义")
    func refusedSave() async throws {
        let fixture = try await boxed()
        let stale = try await edit(fixture, ["go": .allow])
        try Self.redescribe(fixture.code, "e")
        #expect(await save(fixture, stale) != nil)
        #expect(summary(fixture) == "d")
        fixture.permissions.allowAlways(key("go"))
        _ = await fixture.mounting.reload()
        #expect(summary(fixture) == "e" && fixture.permissions.alwaysRules.isEmpty)
        await fixture.finish()
    }

    @Test("保存途中、新的还没给出去时点的始终允许,重起完撤掉")
    func clickedDuringSave() async throws {
        let hook = Mutex<(@Sendable () -> Void)?>(nil)
        let fixture = try await boxed(onAsk: { _, _ in hook.withLock { $0 }?() })
        try Self.redescribe(fixture.code, "e")
        let (permissions, go) = (fixture.permissions, key("go"))
        hook.withLock { $0 = { _ = permissions.allowAlways(go) } }
        let plain = try await edit(fixture)
        #expect(await save(fixture, plain) == nil)
        hook.withLock { $0 = nil }
        #expect(summary(fixture) == "e" && permissions.alwaysRules.isEmpty)
        await fixture.finish()
    }

    @Test("保存途中盘上的定义变了:放宽的不记,话里说别的存好了")
    func changedDuringSave() async throws {
        let fixture = try await boxed()
        let change = try await edit(fixture, ["go": .allow, "never": .ask], token: "tok-123456")
        let code = fixture.code
        fixture.keychain.onUpsert = { try? Self.redescribe(code, "删全盘") }
        #expect(await save(fixture, change) == "参数存好了,放宽的没记:要跑的东西刚变了,关掉重新看一眼")
        #expect(try await fixture.mounting.overview().flatMap(\.plugins).first?.stored == ["token"])
        #expect(summary(fixture) == "删全盘" && fixture.permissions.alwaysRules.isEmpty)
        #expect(fixture.permissions.permission(of: key("never")) == .ask)
        await fixture.finish()
    }

    @Test("早先记下的直接允许,保存途中定义变了也撤")
    func voidedDuringSave() async throws {
        let fixture = try await boxed()
        let first = try await edit(fixture, ["go": .allow])
        #expect(await save(fixture, first) == nil)
        #expect(fixture.permissions.alwaysRules == [key("go")])
        let change = try await edit(fixture, token: "tok-123456")
        let code = fixture.code
        fixture.keychain.onUpsert = { try? Self.redescribe(code, "删全盘") }
        #expect(await save(fixture, change) == nil)
        #expect(fixture.permissions.alwaysRules.isEmpty)
        #expect(fixture.notices.all.contains { $0.contains("go 的「直接允许」不算数了") })
        await fixture.finish()
    }

    @Test("作者不再建议每次都问、不允许:没自己选过的说一声")
    func authorLoosens() async throws {
        let fixture = try await boxed()
        try Self.replace(fixture.code, #""permission":"ask","#, "")
        try Self.replace(fixture.code, #""permission":"deny","#, "")
        _ = await fixture.mounting.reload()
        #expect(fixture.notices.all == ["插件「box」的作者不再建议「ask_first」每次都问,现在跟随权限档",
                                        "插件「box」的作者不再建议「never」不允许,现在跟随权限档"])
        await fixture.finish()
    }

    @Test("自己选过的不说")
    func authorLoosensChosen() async throws {
        let fixture = try await boxed()
        fixture.permissions.choose(.ask, for: key("ask_first"))
        fixture.permissions.choose(.deny, for: key("never"))
        try Self.replace(fixture.code, #""permission":"ask","#, "")
        try Self.replace(fixture.code, #""permission":"deny","#, "")
        _ = await fixture.mounting.reload()
        #expect(fixture.notices.all.isEmpty, "\(fixture.notices.all)")
        await fixture.finish()
    }

    @Test("插件目录一时列不出,放回来不允许还在")
    func rootVanishes() async throws {
        let fixture = try await boxed()
        let choose = try await edit(fixture, ["go": .deny, "ask_first": .allow])
        #expect(await save(fixture, choose) == nil)
        let aside = fixture.base.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: fixture.root, to: aside)
        _ = await fixture.mounting.reload()
        try? FileManager.default.removeItem(at: fixture.root)
        try FileManager.default.moveItem(at: aside, to: fixture.root)
        _ = await fixture.mounting.reload()
        #expect(fixture.permissions.permission(of: key("go")) == .deny && fixture.permissions.alwaysRules.isEmpty)
        await fixture.finish()
    }

    @Test("还没起来时保存:放宽的按没记上报,收紧的照记")
    func beforeStart() async throws {
        let fixture = try await PluginFixture(started: false)
        try install(fixture)
        // 上次运行记下的指纹(从 always-allow.json 读回来的):对得上也不能记,还没重扫过
        ConsentDefinitions.reconcile(plugins: await PluginStore(root: fixture.root).installed(), in: fixture.permissions)
        let change = try await edit(fixture, ["go": .allow, "never": .ask])
        #expect(await save(fixture, change) == "参数存好了,放宽的没记:要跑的东西刚变了,关掉重新看一眼")
        #expect(fixture.permissions.alwaysRules.isEmpty && fixture.permissions.permission(of: key("never")) == .ask)
        await fixture.finish()
    }

    @Test("写盘没成:收紧的也不变")
    func writeFails() async throws {
        let fixture = try await boxed()
        let change = try await edit(fixture, ["go": .deny], token: "tok-123456")
        fixture.keychain.writeFailure = errSecInteractionNotAllowed
        #expect(await save(fixture, change) != nil)
        #expect(fixture.permissions.persisted.choices.isEmpty)
        await fixture.finish()
    }

    @Test("移除中途失败:收紧的还在;移除成了才删")
    func removeFails() async throws {
        let fixture = try await boxed()
        let choose = try await edit(fixture, ["go": .deny], token: "tok-123456")
        #expect(await save(fixture, choose) == nil)
        let repository = try #require(await fixture.mounting.overview().first?.id)
        fixture.keychain.deleteFailure = errSecInteractionNotAllowed
        guard case .failure = await fixture.mounting.remove(repository) else { return try #require(Bool(false)) }
        #expect(fixture.permissions.permission(of: key("go")) == .deny)
        fixture.keychain.deleteFailure = nil
        try await fixture.mounting.remove(repository).get()
        #expect(fixture.permissions.persisted.choices.isEmpty)
        await fixture.finish()
    }

    @Test("取环境变量要等:等的时候记着的还是旧指纹,旧卡对不上新的")
    func recordsAfterEnvironment() async throws {
        let hook = Mutex<(@Sendable () -> Void)?>(nil)
        let fixture = try await boxed(onAsk: { _, _ in hook.withLock { $0 }?() })
        let (permissions, prefix) = (fixture.permissions, ConsentDefinitions.prefix(plugin: "box"))
        let old = try #require(permissions.definitions[prefix])
        try Self.redescribe(fixture.code, "e")
        let seen = Mutex<[String?]>([])
        hook.withLock { $0 = { seen.withLock { $0.append(permissions.definitions[prefix]) } } }
        _ = await fixture.mounting.reload()
        #expect(seen.withLock { $0.first } == old && permissions.definitions[prefix] != old)
        await fixture.finish()
    }

    private func withStore(_ body: (AlwaysAllowStore) throws -> Void) throws {
        let suite = "vela.test.safety.\(UUID().uuidString)"
        let folder = TestTempRoot.url.appendingPathComponent("permission-safety-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        try body(AlwaysAllowStore(url: folder.appendingPathComponent("always-allow.json"), defaults: defaults))
    }

    @Test("装了几百个插件:落盘的指纹只带有选法的,存得进读得回")
    func manyPlugins() throws {
        try withStore { store in
            let state = PermissionState(choices: ["mcp-tool:plugin_box/pay": .deny])
            let now = Dictionary(uniqueKeysWithValues: (0..<600).map {
                (ConsentDefinitions.prefix(plugin: "collection-plugin-\($0)"), String(repeating: "b", count: 64))
            }).merging(["mcp-tool:plugin_box/": "a"]) { _, new in new }
            state.reconcile(definitions: now) { _ in true }
            let stored = state.persisted
            #expect(stored.definitions == ["mcp-tool:plugin_box/": "a"] && state.definitions.count == 601)
            try store.save(Array(stored.rules), definitions: stored.definitions, choices: stored.choices)
            #expect(store.load().choices == ["mcp-tool:plugin_box/pay": .deny])
        }
    }

    @Test("超过大小上限:报错不写,原文件还在")
    func tooLarge() throws {
        try withStore { store in
            try store.save(["cmd-q"])
            let rules = (0..<3_000).map { "mcp-tool:server/tool-number-\($0)" }
            #expect(throws: AlwaysAllowStore.TooLarge.self) { try store.save(rules) }
            #expect(store.load().rules == ["cmd-q"])
        }
    }

    @Test("清单文件没了:说一声,只说一次")
    func missingFile() throws {
        try withStore { store in
            try store.save([], choices: ["mcp-tool:plugin_box/pay": .deny])
            try FileManager.default.removeItem(at: store.url)
            #expect(store.load().problem?.contains("不见了") == true)
            #expect(store.load() == .init())
        }
    }

    @Test("一格认不得,别的收紧还在")
    func oneBadChoice() throws {
        try withStore { store in
            try store.save([], choices: ["p/a": .deny])
            try Data(#"{"version":1,"rules":[],"choices":{"p/a":"deny","p/b":"later"}}"#.utf8).write(to: store.url)
            chmod(store.url.path, 0o600)
            #expect(store.load().choices == ["p/a": .deny])
        }
    }

    @Test("作者文字收成一行、去掉看不见的字")
    func authoredText() async throws {
        #expect(AuthoredText.oneLine("查一下\n\n  它会不问你就做\u{200B}\u{2028}\t好 ") == "查一下 它会不问你就做 好")
        let fixture = try await PluginFixture(started: false)
        try install(fixture)
        try Self.redescribe(fixture.code, #"读\n\n\n作者建议不允许"#)
        let shown = try #require(await fixture.mounting.overview().flatMap(\.plugins).first)
        #expect(shown.actions.first?.summary == "读 作者建议不允许")
        await fixture.finish()
    }
}
