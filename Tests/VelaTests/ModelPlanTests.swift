import AgentCore
import Foundation
import Provider
import Testing
@testable import Vela

@Suite("模型装配:用哪个地址、key、名字")
struct ModelPlanTests {
    private let textOnly = ModelRequest(system: "s", items: [.user("hi")])
    private let withImage = ModelRequest(system: "s", items: [.observation(Observation(text: "屏幕", imageJPEG: Data([1])))])
    private let flash = Wire.Sent(url: Fixtures.zhipuURL, authorization: "Bearer sk-z", model: "flash")
    private let eyes = Wire.Sent(url: Fixtures.otherURL, authorization: "Bearer sk-o", model: "eyes")

    /// 依次发:无图决策、带图决策、look(没装时缺第三项)
    private func traffic(_ config: ModelConfig, _ keys: ModelKeyResolver? = nil) async throws -> [Wire.Sent] {
        let wire = Wire()
        let models = ModelPlan(config: config, keys: try keys ?? Fixtures.resolver())
            .models(transport: wire.transport) { $0 }
        _ = try await models.brain.complete(textOnly)
        _ = try await models.brain.complete(withImage)
        if let vision = models.vision { _ = try await vision.complete(withImage) }
        return wire.drain()
    }

    @Test("和决策模型一样且它能看图:三类请求都发它")
    func same() async throws {
        #expect(try await traffic(Fixtures.config()) == [flash, flash, flash])
    }

    @Test("决策模型自己能看图:之前附的图仍在请求里,不被「更早的图去掉」拿掉")
    func brainKeepsEarlierImages() async throws {
        let wire = Wire()
        let models = ModelPlan(config: Fixtures.config(), keys: try Fixtures.resolver()).models(transport: wire.transport) { $0 }
        #expect(!(models.brain is ImageRoutingModel))
    }

    @Test("指定看图模型:带图与 look 发它的地址、key、名字")
    func separate() async throws {
        #expect(try await traffic(Fixtures.config(decision: "text", vision: Fixtures.eyes))
            == [Wire.Sent(url: Fixtures.zhipuURL, authorization: "Bearer sk-z", model: "text"), eyes, eyes])
    }

    @Test("不看图,或决策模型看不了又选了「一样」:图不发,不装 look")
    func noVision() async throws {
        for config in [Fixtures.config(vision: .off), Fixtures.config(decision: "text")] {
            let plan = ModelPlan(config: config, keys: try Fixtures.resolver())
            #expect(plan.look == .off && plan.imageRoute == .none)
            let sent = try await traffic(config)
            #expect(sent.count == 2)
            #expect(sent.allSatisfy { $0.url == Fixtures.zhipuURL })
        }
    }

    @Test("输出上限跟着模型走")
    func maxOutput() throws {
        let plan = ModelPlan(config: Fixtures.config(decision: "text"), keys: try Fixtures.resolver())
        #expect(plan.brain?.maxOutputTokens == 8_192)
    }

    @Test("没选决策模型、缺 key:一用就报;看图那家缺 key:look 装着但报错,图不发")
    func missing() throws {
        var none = Fixtures.config()
        none.decision = nil
        #expect(ModelPlan(config: none, keys: try Fixtures.resolver()).brain == nil)
        #expect(ModelPlan(config: Fixtures.config(), keys: try Fixtures.resolver(environment: nil)).brain == nil)
        let plan = ModelPlan(config: Fixtures.config(vision: Fixtures.eyes), keys: try Fixtures.resolver(otherKey: nil))
        #expect(plan.look == .unconfigured && plan.imageRoute == .none)
    }

    @Test("本机服务没有 key 也能用,不带 Authorization")
    func loopbackWithoutKey() async throws {
        let local = ModelProvider(id: "l", name: "本机", address: "http://localhost:11434/v1", models: Fixtures.other.models)
        let config = ModelConfig(providers: [local], decision: ModelRef(provider: "l", model: "eyes"), vision: .off)
        let sent = try await traffic(config, try Fixtures.resolver(otherKey: nil))
        #expect(sent.first == Wire.Sent(url: "http://localhost:11434/v1/chat/completions", authorization: "", model: "eyes"))
    }

    @Test("地址非法:报一句,不退回默认主机")
    func invalidAddress() throws {
        var config = Fixtures.config()
        config.providers[0].address = "http://api.example.com"
        let plan = ModelPlan(config: config, keys: try Fixtures.resolver())
        #expect(plan.brain == nil)
        #expect(plan.problems.first?.contains("智谱") == true)
    }
}
