import AgentCore
import Foundation
import Provider
import Testing
@testable import Vela

@Suite("添加与编辑供应商的弹窗")
@MainActor
struct ProviderDraftTests {
    private let keychain = MemoryKeychain()

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [URLRequest] = []
        var all: [URLRequest] { lock.withLock { values } }
        func add(_ value: URLRequest) { lock.withLock { values.append(value) } }
    }

    private func draft(_ template: String = "zhipu", provider: ModelProvider? = nil, status: Int = 200,
                       body: String = #"{"data":[{"id":"glm-5.3-flash"},{"id":"new-model"}]}"#,
                       seen: Seen = Seen(), wire: Wire = Wire()) throws -> ProviderDraft {
        let resolver = ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: { nil })
        let chosen = try #require(ProviderTemplate.all.first { $0.id == template })
        return ProviderDraft(template: chosen, existing: provider, keys: resolver, transport: wire.transport) { request in
            seen.add(request)
            return (Data(body.utf8), status)
        }
    }

    @Test("选模板:名字与地址预填,打开不发请求;key 和模型都没有时说还缺什么")
    func template() throws {
        let seen = Seen()
        let draft = try draft(seen: seen)
        #expect(draft.name == "智谱" && draft.address == ModelEndpoint.defaultText)
        #expect(!draft.hasStoredKey && draft.visibleModels.isEmpty && seen.all.isEmpty)
        #expect(draft.problems == ["至少勾一个模型"])
    }

    @Test("没存的 key 直接拿去获取,不落盘;已知模型带上模板里的参数")
    func fetchWithTypedKey() async throws {
        let seen = Seen()
        let draft = try draft(seen: seen)
        draft.key = " sk-typed-123 "
        await draft.fetch()
        #expect(seen.all.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer sk-typed-123"])
        #expect(keychain.accounts.isEmpty)
        #expect(draft.visibleModels.map(\.id) == ["glm-5.3-flash", "new-model"])
        #expect(draft.visibleModels[0].seesImages && draft.visibleModels[0].contextWindow == 1_000_000)
        #expect(draft.visibleModels[1].contextWindow == ModelDefaults.contextWindow)
    }

    @Test("再获取一次:勾过的模型与改过的参数留着,排在前面")
    func fetchKeepsChecked() async throws {
        let existing = ModelProvider(id: "p", name: "智谱", address: ModelEndpoint.defaultText, models: [
            ModelEntry(id: "mine", seesImages: true, contextWindow: 9_000, maxOutputTokens: 300),
        ])
        try ModelKeyStore(store: keychain).save("sk-stored", for: .default)
        let seen = Seen()
        let draft = try draft(provider: existing, seen: seen)
        #expect(draft.hasStoredKey)
        await draft.fetch()
        #expect(seen.all.first?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-stored")
        #expect(draft.visibleModels.map(\.id) == ["mine", "glm-5.3-flash", "new-model"])
        #expect(draft.result.models == existing.models)
        #expect(draft.result.id == "p")
    }

    @Test("没有 key、地址不对、key 带空格:不发请求,写明原因")
    func noRequest() async throws {
        let seen = Seen()
        let draft = try draft(seen: seen)
        await draft.fetch()
        #expect(draft.fetchFailure != nil)
        draft.key = "sk a"
        await draft.fetch()
        #expect(draft.fetchFailure == ModelKeyError.invalidCharacters.errorDescription)
        draft.key = "sk-ok"
        draft.address = "http://api.example.com"
        await draft.fetch()
        #expect(draft.fetchFailure != nil && seen.all.isEmpty)
    }

    @Test("拿不到清单:说一句,手动加模型名")
    func failureThenManual() async throws {
        let draft = try draft("zhipu-coding", status: 404)
        draft.key = "sk-ok"
        await draft.fetch()
        #expect(draft.fetchFailure == ModelListError.unsupported.description)
        draft.manualName = "  glm-5.3 "
        draft.addManual()
        #expect(draft.manualName.isEmpty)
        #expect(draft.result.models.map(\.id) == ["glm-5.3"])
        #expect(draft.result.models.first?.contextWindow == 1_000_000)
        #expect(draft.problems.isEmpty)
    }

    @Test("搜索只筛显示;勾选与取消决定保存哪些")
    func searchAndCheck() async throws {
        let draft = try draft()
        draft.key = "sk-ok"
        await draft.fetch()
        draft.search = "new"
        #expect(draft.visibleModels.map(\.id) == ["new-model"])
        draft.setChecked("new-model", true)
        draft.setChecked("glm-5.3-flash", true)
        draft.setChecked("new-model", false)
        #expect(draft.result.models.map(\.id) == ["glm-5.3-flash"])
    }

    @Test("测试:用没存的 key 发一条;能看图就带图")
    func probe() async throws {
        let wire = Wire()
        let draft = try draft(wire: wire)
        draft.key = "sk-typed-123"
        draft.manualName = "glm-5.3-flash"
        draft.addManual()
        await draft.test("glm-5.3-flash")
        #expect(wire.drain() == [Wire.Sent(url: Fixtures.zhipuURL, authorization: "Bearer sk-typed-123",
                                           model: "glm-5.3-flash")])
        guard case .passed = draft.tests["glm-5.3-flash"] else {
            Issue.record("应当通过")
            return
        }
        #expect(keychain.accounts.isEmpty)
    }

    @Test("测试结果归类", arguments: [
        (ModelError.http(401, "x"), false, "key 不对,或没有权限"),
        (.http(403, "x"), true, "key 不对,或没有权限"),
        (.http(400, "no image"), true, "接口不收这张图,把「能看图」关掉再试。接口原话:no image"),
        (.http(404, "x"), false, "接口返回 HTTP 404:x"),
        (.timedOut, false, "等了 30 秒没有回应"),
        (.transportFailed("断了"), false, "连不上:断了"),
    ])
    func outcomes(error: ModelError, image: Bool, message: String) {
        #expect(ModelProbe.outcome(of: error, sentImage: image, seconds: 1) == .failed(message))
    }

    @Test("思考把输出用光也算通")
    func emptyReplyPasses() {
        #expect(ModelProbe.outcome(of: ModelError.emptyReply, sentImage: false, seconds: 2) == .passed(seconds: 2))
    }
}
