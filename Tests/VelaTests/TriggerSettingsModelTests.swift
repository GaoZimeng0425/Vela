import EventCore
import Foundation
import SecretVault
import Testing
import TestTempRoot
@testable import Vela

/// 「Webhook 与定时」页的页面数据(ADR-0035、ADR-0040):存进钥匙串成了、没成,页面都与文件此刻的状态一致。
/// 钥匙串一律是内存替身,密钥是编出来的。没接文件监视:页面打开之后的手改,要靠点的那一下自己看到
@Suite("TriggerSettingsModel", .timeLimit(.minutes(1)))
struct TriggerSettingsModelTests {
    private struct Rig {
        let dir: URL
        let sources: TriggerSources
        let model: TriggerSettingsModel
        var file: URL { dir.appendingPathComponent("triggers.json") }
    }

    private struct Shown {
        let load: TriggerConfigLoad
        let problems: [String]
        let plaintextSecrets: Int
        let failures: [String]
        let saving: Bool
    }

    /// 页面此刻显示的各项,一次读齐
    @MainActor
    private func shown(_ rig: Rig) -> Shown {
        Shown(load: rig.model.load, problems: rig.model.problems, plaintextSecrets: rig.model.plaintextSecretCount,
              failures: rig.model.failures, saving: rig.model.saving)
    }

    /// 文件里先放好 `config`,读进来、页面打开过一次
    @MainActor
    private func makeRig(_ config: TriggerConfig, keychain: any KeychainStoring) throws -> Rig {
        let dir = TestTempRoot.url.appendingPathComponent("vela-trigger-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("triggers.json")
        try RegularFile.write(try TriggerConfig.fileData(config), to: file)
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let reloader = TriggerRouteReloader.make(routes: routes, triggersURL: file)
        let startup = reloader.reloadRoutes()
        let sources = TriggerSources(reloader: reloader, hub: EventHub(store: .inMemory(), routes: routes.current),
                                     notices: .init(routeLoad: { _ in }, problem: { _ in }, message: { _ in }),
                                     stateURL: nil, secrets: ConfigSecrets(store: keychain), port: { _ in 0 })
        sources.report(startup)
        let model = TriggerSettingsModel(triggers: sources)
        model.refresh()
        return Rig(dir: dir, sources: sources, model: model)
    }

    private func webhook(_ name: String, _ instruction: String = "看构建", secret: String = "0123456789abcdef-webhook") -> WebhookTrigger {
        WebhookTrigger(name: name, title: nil, instruction: instruction, secret: secret)
    }

    @Test("存进钥匙串:成了明文条数归零,页面上是读回来的那一份,文件里没有明文")
    func storesSecrets() async throws {
        let keychain = MemoryKeychain()
        let rig = try await makeRig(TriggerConfig(webhooks: [webhook("ci"), webhook("deploy")]), keychain: keychain)
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        var state = await shown(rig)
        #expect(state.plaintextSecrets == 2)

        await rig.model.storeSecrets()
        state = await shown(rig)
        #expect(state.plaintextSecrets == 0 && state.load.origin == .file && state.failures.isEmpty && !state.saving)
        #expect(state.load.config.webhooks.map(\.key) == [.keychain, .keychain])
        #expect(keychain.accounts == ["webhook/ci", "webhook/deploy"])
        #expect(!(try String(contentsOf: rig.file, encoding: .utf8)).contains("0123456789abcdef"))
    }

    @Test("页面打开之后 triggers.json 被改坏,再点「存进钥匙串」:没存成,页面换成文件此刻的样子;改好了再点,原因清掉")
    func followsBrokenFile() async throws {
        let keychain = MemoryKeychain()
        let rig = try await makeRig(TriggerConfig(webhooks: [webhook("ci")]), keychain: keychain)
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        let broken = Data("{不是 JSON".utf8)
        try RegularFile.write(broken, to: rig.file)

        await rig.model.storeSecrets()
        var state = await shown(rig)
        #expect(state.load.origin == .previous && state.plaintextSecrets == 0 && state.problems.count == 1)
        #expect(state.failures == ["triggers.json 有错、没有采用,先改好再存:"] + state.problems)
        #expect(try Data(contentsOf: rig.file) == broken && keychain.accounts.isEmpty)

        try RegularFile.write(try TriggerConfig.fileData(TriggerConfig(webhooks: [webhook("ci", "手改过")])), to: rig.file)
        await rig.model.storeSecrets()
        state = await shown(rig)
        #expect(state.failures.isEmpty && state.problems.isEmpty && state.load.config.webhooks.map(\.instruction) == ["手改过"])
    }

    @Test("页面打开之后 triggers.json 换了一份,钥匙串只存进一条就不行了:文件逐字不变、钥匙串不留半截,页面上是换过的那一份,原因还在",
          arguments: [false, true])
    func failsHalfway(routesBroken: Bool) async throws {
        let keychain = HalfwayKeychain()
        let rig = try await makeRig(TriggerConfig(webhooks: [webhook("ci")]), keychain: keychain)
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        let edited = TriggerConfig(webhooks: [webhook("ci", "手改过"), webhook("deploy")])
        let bytes = try TriggerConfig.fileData(edited)
        try RegularFile.write(bytes, to: rig.file)
        if routesBroken { try Data("{不是 JSON".utf8).write(to: rig.dir.appendingPathComponent("routes.json")) }

        await rig.model.storeSecrets()
        var state = await shown(rig)
        #expect(state.load == TriggerConfigLoad(config: edited, origin: .file, problems: []))
        #expect(state.plaintextSecrets == 2 && state.problems.isEmpty)
        #expect(try Data(contentsOf: rig.file) == bytes)
        #expect(keychain.written == ["webhook/ci"] && keychain.inner.accounts.isEmpty)

        // 观察点那一份晚到一步(同一次读的结果):原因不会被它清掉
        await rig.model.apply(state.load)
        state = await shown(rig)
        #expect(state.failures.count == 1 && state.failures.first?.hasPrefix("密钥没存进钥匙串") == true)
        // 再打开一次页面:上一次的原因不带过来
        await rig.model.refresh()
        state = await shown(rig)
        #expect(state.failures.isEmpty && state.load.config == edited)
    }
}
