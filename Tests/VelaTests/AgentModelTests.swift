import AgentCore
import Foundation
import Session
import Testing
@testable import Vela

/// 按 agent 配模型与思考强度(ADR-0047)
@Suite("按 agent 配模型")
struct AgentModelTests {
    private func runtime(_ wire: Wire) throws -> ModelRuntime {
        ModelRuntime(config: Fixtures.config(), keys: try Fixtures.resolver(), transport: wire.transport,
                     watch: { _ in }, wrapping: { $0 })
    }

    @Test("引用:供应商名/模型名,或唯一的模型名;认不出、撞名的说清")
    func references() {
        var config = Fixtures.config()
        #expect(config.resolve(reference: "别家/eyes") == .success(ModelRef(provider: "o", model: "eyes")))
        #expect(config.resolve(reference: "text") == .success(ModelRef(provider: "z", model: "text")))
        #expect(config.resolve(reference: "没有") == .failure(.unknown("没有")))
        config.providers[1].models.append(config.providers[0].models[0])
        #expect(config.resolve(reference: "flash") == .failure(.ambiguous("flash")))
        #expect(config.resolve(reference: "别家/flash") == .success(ModelRef(provider: "o", model: "flash")))
    }

    @Test("配了模型的发给它,窗口与记录里的名字跟着")
    func choosesModel() async throws {
        let wire = Wire()
        let runtime = try runtime(wire)
        let request = ModelRequest(system: "s", items: [.user("hi")])
        let choice = AgentModelChoice(model: "别家/eyes")
        _ = try await runtime.model { choice }.complete(request)
        #expect(wire.drain().map(\.model) == ["eyes"])
        #expect(runtime.modelName(for: choice) == "eyes" && runtime.contextWindow(for: choice) == 128_000)
    }

    @Test("指的那个没密钥、或认不出:报出来,请求一条也不发给别家")
    func neverFallsBackToAnotherProvider() async throws {
        let wire = Wire()
        let runtime = ModelRuntime(config: Fixtures.config(), keys: try Fixtures.resolver(otherKey: nil), transport: wire.transport,
                                   watch: { _ in }, wrapping: { $0 })
        let request = ModelRequest(system: "s", items: [.user("hi")])
        for reference in ["别家/eyes", "没有"] {
            let choice = AgentModelChoice(model: reference)
            await #expect(throws: ModelChoiceUnusable.self) { try await runtime.model { choice }.complete(request) }
            let profile = AgentProfile(id: "git", summary: "s", systemPrompt: "p", model: reference)
            #expect(runtime.problems(for: [profile]).first?.hasPrefix("git.json:模型「\(reference)」") == true)
        }
        #expect(wire.drain().isEmpty)
    }

    @Test("main.json 写了模型与强度时,对话里改的盖在它上面;配置换了就按新的来")
    func conversationOverride() async throws {
        let defaults = TempDefaults()
        let runtime = try runtime(Wire())
        runtime.followEffortChoices(in: defaults.defaults)
        let pinned = AgentModelChoice(model: "别家/eyes", effort: "max")
        runtime.mainChoice = pinned
        ModelPreferences.chooseEffort("high", in: defaults.defaults)
        #expect(runtime.overrideMainModel(ModelRef(provider: "z", model: "text")))
        #expect(runtime.mainChoice == AgentModelChoice(model: "智谱/text", effort: "high"))
        runtime.mainChoice = pinned // 重载读到同一份:临时改的留着
        #expect(runtime.mainChoice.effort == "high")
        runtime.mainChoice = AgentModelChoice()
        #expect(runtime.mainChoice.isGlobal && !runtime.overrideMainModel(ModelRef(provider: "z", model: "text")))
        ModelPreferences.chooseEffort("low", in: defaults.defaults)
        #expect(runtime.mainChoice.isGlobal)
    }

    @Test("配置文件里的 model、effort 读得进、写得回;强度只认那几档,外部 agent 不收")
    func fileKeys() throws {
        let data = Data(#"{"summary": "s", "systemPrompt": "p", "model": "别家/eyes", "effort": "max"}"#.utf8)
        let draft = try AgentProfileFile.parse(data).get()
        let profile = try AgentProfileStore.resolve(id: "git", draft: draft, base: nil).get()
        #expect(profile.model == "别家/eyes" && profile.effort == "max")
        #expect(AgentProfileFile.parse(try AgentProfileFile.fileData(AgentProfileFile.Draft(complete: profile))).map(\.effort)
            == .success("max"))
        #expect(AgentProfileStore.fileProblems(id: "git", in: Data(#"{"effort": "turbo"}"#.utf8)) == ["effort 要是 low、high、max 之一"])
        #expect(!AgentProfileStore.fileProblems(id: "opencode", in: Data(#"{"model": "flash"}"#.utf8)).isEmpty)
    }
}
