import AgentCore
import Foundation
import Provider
import SecretVault
import Testing
@testable import Vela

@Suite("模型装配:用哪个地址、key、名字")
struct ModelPlanTests {
    private func choices(brainURL: String = "", visionURL: String = "", sees: Bool, multimodal: Bool = true,
                         vision: String = "eyes") -> ModelChoices {
        ModelChoices(brainEndpointText: brainURL, visionEndpointText: visionURL, brainModel: "brain",
                     visionModel: vision, brainSeesImages: sees, multimodal: multimodal)
    }

    private func plan(_ choices: ModelChoices, keys: [String: String] = [:], environment: String? = "sk-z") throws -> ModelPlan {
        let keychain = MemoryKeychain()
        let store = ModelKeyStore(store: keychain)
        for (url, key) in keys { try store.save(key, for: try ModelEndpoint.parse(url).get()) }
        return ModelPlan(choices: choices, keys: ModelKeyResolver(keys: store, takeEnvironmentKey: { environment }))
    }

    @Test("能看图:带图请求发给决策模型,look 用决策模型的地址、key、名字")
    func brainSees() throws {
        let plan = try plan(choices(sees: true, multimodal: false))
        let brain = ModelTarget(endpoint: .default, key: "sk-z", model: "brain")
        #expect(plan.brain == brain)
        #expect(plan.imageRoute == .brain)
        #expect(plan.look == .target(brain))
    }

    @Test("不能看图、多模态开:单独的视觉模型;地址留空与决策相同,共用 key")
    func separateVision() throws {
        let plan = try plan(choices(sees: false))
        let eyes = ModelTarget(endpoint: .default, key: "sk-z", model: "eyes")
        #expect(plan.imageRoute == .vision(eyes))
        #expect(plan.look == .target(eyes))
    }

    @Test("视觉地址单独填:用它那个来源的 key,不借决策模型的")
    func visionOwnEndpoint() throws {
        let url = "https://v.example.com/v1"
        let withKey = try plan(choices(visionURL: url, sees: false), keys: [url: "sk-v"])
        let eyes = ModelTarget(endpoint: try ModelEndpoint.parse(url).get(), key: "sk-v", model: "eyes")
        #expect(withKey.look == .target(eyes))
        let without = try plan(choices(visionURL: url, sees: false))
        #expect(without.imageRoute == .none)
        #expect(without.look == .unconfigured)
    }

    @Test("不能看图、多模态关:图不发,look 不装")
    func noVision() throws {
        let plan = try plan(choices(sees: false, multimodal: false))
        #expect(plan.imageRoute == .none)
        #expect(plan.look == .off)
    }

    @Test("换了决策地址:默认智谱的 key 不跟过去")
    func noKeyForOtherHost() throws {
        let plan = try plan(choices(brainURL: "https://api.example.com/v1", sees: true))
        #expect(plan.brain == nil)
        #expect(plan.look == .off)
    }

    @Test("地址非法:不退回默认主机,报一句")
    func invalidEndpoint() throws {
        let brain = try plan(choices(brainURL: "http://api.example.com", sees: true))
        #expect(brain.brain == nil)
        #expect(!brain.problems.isEmpty)
        let vision = try plan(choices(visionURL: "nonsense", sees: false))
        #expect(vision.imageRoute == .none)
        #expect(!vision.problems.isEmpty)
    }

    @Test("能看图的默认值 = 多模态开着且两个模型名相同;没有视觉模型算不同", arguments: [
        (true, "glm-5.3-flash", "glm-5.3-flash", true),
        (true, "glm-5.3", "glm-5.3-flash", false),
        (false, "glm-5.3-flash", "glm-5.3-flash", false),
    ])
    func defaultSees(multimodal: Bool, brain: String, vision: String, expected: Bool) {
        #expect(ModelPreferences.defaultBrainSeesImages(multimodal: multimodal, brain: brain, vision: vision) == expected)
    }

    @Test("生效的视觉模型名:填了照用;没填时看视觉请求实际去哪:智谱用默认名,别家没有")
    func effectiveVisionName() throws {
        let other = try ModelEndpoint.parse("https://api.example.com/v1").get()
        func name(_ stored: String, _ address: String, _ brain: ModelEndpoint?) -> String? {
            ModelPreferences.effectiveVisionModel(stored: stored, visionEndpointText: address, brainEndpoint: brain)
        }
        #expect(name("eyes", "", other) == "eyes")
        #expect(name("", "", .default) == ModelPreferences.defaultVision)
        #expect(name("", ModelEndpoint.defaultText, other) == ModelPreferences.defaultVision)
        #expect(name("", "https://v.example.com/v1", .default) == nil)
        #expect(name("", " ", other) == nil)
        #expect(!ModelPreferences.defaultBrainSeesImages(multimodal: true, brain: ModelPreferences.defaultVision, vision: nil))
    }

    // MARK: - 装出来的客户端实际发出什么

    private struct Sent: Equatable {
        let url: String
        let authorization: String
        let model: String
    }

    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [Sent] = []
        private var sentBodies: [String] = []

        /// 到目前为止发出的请求正文,原样
        var bodies: [String] { lock.withLock { sentBodies } }

        /// 取走到目前为止发出的请求
        func drain() -> [Sent] {
            lock.withLock {
                defer { requests = [] }
                return requests
            }
        }

        var transport: OpenAICompatibleClient.Transporting {
            { request in
                let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                self.lock.withLock {
                    self.sentBodies.append(request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "")
                    self.requests.append(Sent(url: request.url?.absoluteString ?? "",
                                              authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
                                              model: body?["model"] as? String ?? ""))
                }
                let lines = AsyncThrowingStream<String, Error> { continuation in
                    continuation.yield(#"data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}"#)
                    continuation.yield("data: [DONE]")
                    continuation.finish()
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (lines, response)
            }
        }
    }

    private let textOnly = ModelRequest(system: "s", items: [.user("hi")])
    private let withImage = ModelRequest(system: "s", items: [.observation(Observation(text: "屏幕", imageJPEG: Data([1])))])

    /// 依次发:无图决策、带图决策、look;返回三次实际发出的东西(没装 look 时第三项缺)
    private func wireTraffic(_ plan: ModelPlan) async throws -> [Sent] {
        let wire = Wire()
        let models = plan.models(transport: wire.transport, wrapping: { $0 })
        _ = try await models.brain.complete(textOnly)
        _ = try await models.brain.complete(withImage)
        if let vision = models.vision { _ = try await vision.complete(withImage) }
        return wire.drain()
    }

    @Test("单独的视觉模型:无图发决策地址,带图与 look 发视觉地址、视觉 key、视觉名字")
    func wireSeparateVision() async throws {
        let url = "https://v.example.com/v1"
        let sent = try await wireTraffic(try plan(choices(visionURL: url, sees: false), keys: [url: "sk-v"]))
        let brain = Sent(url: ModelEndpoint.default.requestURL.absoluteString, authorization: "Bearer sk-z", model: "brain")
        let eyes = Sent(url: url + "/chat/completions", authorization: "Bearer sk-v", model: "eyes")
        #expect(sent == [brain, eyes, eyes])
    }

    @Test("能看图:三类请求都发决策模型")
    func wireBrainSees() async throws {
        let url = "https://api.example.com/v1"
        let sent = try await wireTraffic(try plan(choices(brainURL: url, sees: true), keys: [url: "sk-t"]))
        let brain = Sent(url: url + "/chat/completions", authorization: "Bearer sk-t", model: "brain")
        #expect(sent == [brain, brain, brain])
    }

    @Test("自填地址的决策模型、带图决策与 look:发出去的正文里都没有明文密钥(ADR-0040)")
    func everyClientMasksSecrets() async throws {
        let brainURL = "https://api.example.com/v1", visionURL = "https://v.example.com/v1"
        let plan = try plan(choices(brainURL: brainURL, visionURL: visionURL, sees: false),
                            keys: [brainURL: "sk-t", visionURL: "sk-v"])
        let wire = Wire()
        let masker = SecretMasker(vault: InMemoryVault())
        let models = plan.models(transport: wire.transport, wrapping: { MaskingModel(inner: $0, masker: masker) })
        let secret = "hunter2Pass9word"
        let text = ModelRequest(system: "s", items: [.user("password=\(secret)")])
        let image = ModelRequest(system: "s", items: [
            .observation(Observation(text: "password=\(secret)", imageJPEG: Data([1]))),
        ])
        _ = try await models.brain.complete(text)
        _ = try await models.brain.complete(image)
        _ = try await #require(models.vision).complete(image)
        #expect(wire.drain().map(\.model) == ["brain", "eyes", "eyes"])
        #expect(wire.bodies.count == 3)
        for body in wire.bodies {
            #expect(!body.contains(secret))
            #expect(body.contains(SecretRef.openingMark))
        }
    }

    @Test("没有视觉模型:带图决策也发决策模型,不装 look")
    func wireNoVision() async throws {
        let sent = try await wireTraffic(try plan(choices(sees: false, multimodal: false)))
        let brain = Sent(url: ModelEndpoint.default.requestURL.absoluteString, authorization: "Bearer sk-z", model: "brain")
        #expect(sent == [brain, brain])
    }
}
