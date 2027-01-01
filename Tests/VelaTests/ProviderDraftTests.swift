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
                       seen: Seen = Seen(), wire: Wire = Wire(), autoFetchDelay: Duration = .seconds(60)) throws -> ProviderDraft {
        let resolver = ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: { nil })
        let chosen = try #require(ProviderTemplate.all.first { $0.id == template })
        return ProviderDraft(template: chosen, existing: provider, keys: resolver, autoFetchDelay: autoFetchDelay,
                             transport: wire.transport) { request in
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
        #expect(!draft.canSave)
        #expect(draft.nextStep == "填好 key,点「获取模型」")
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

    @Test("新加 Coding Plan:填好 key 自动获取一次,套餐里的三个勾上排最前,别的不勾")
    func codingPlanFetchesByItself() async throws {
        let seen = Seen()
        let body = #"{"data":[{"id":"glm-4.5"},{"id":"glm-5.3"},{"id":"glm-5.3-flash"},{"id":"glm-5.4"}]}"#
        let draft = try draft("zhipu-coding", body: body, seen: seen, autoFetchDelay: .zero)
        draft.key = "sk-half"
        draft.key = "sk-whole"
        await draft.autoFetch?.value
        #expect(seen.all.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer sk-whole"])
        #expect(draft.visibleModels.map(\.id) == ["glm-5.3-flash", "glm-5.4", "glm-5.3", "glm-4.5"])
        #expect(draft.result.models.map(\.id) == ["glm-5.3-flash", "glm-5.4", "glm-5.3"] && draft.canSave)
    }

    @Test("再获取一次:勾过的模型与改过的参数留着,排在前面")
    func fetchKeepsChecked() async throws {
        let existing = ModelProvider(id: "p", name: "智谱", address: ModelEndpoint.defaultText, models: [
            ModelEntry(id: "mine", seesImages: true, contextWindow: 9_000, maxOutputTokens: 300),
        ], usesOriginKey: true)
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
        #expect(draft.canSave)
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
        (.http(400, "no image"), true, "接口返回 HTTP 400:no image。也可能是不收图,可以关掉「能看图」再试"),
        (.http(500, "a\u{1B}[0m\u{202E}b\nc"), false, "接口返回 HTTP 500:a[0mb c"),
        (.http(404, "x"), false, "接口返回 HTTP 404:x"),
        (.timedOut, false, "等了 30 秒没有回应"),
        (.transportFailed("断了"), false, "连不上:断了"),
    ])
    func outcomes(error: ModelError, image: Bool, message: String) {
        #expect(ModelProbe.outcome(of: error, sentImage: image, seconds: 1) == .failed(message))
    }

    @Test("测试有总时限")
    func probeDeadline() async throws {
        let target = ModelTarget(endpoint: .default, key: "k", model: "m")
        let outcome = await ModelProbe.run(target, seesImages: false, limit: .milliseconds(50)) { _ in
            try await Task.sleep(for: .seconds(20)) // 比默认的 30 秒短:传进去的时限没接上就红
            throw URLError(.badServerResponse)
        }
        #expect(outcome == .failed("等了 30 秒没有回应"))
    }

    @Test("思考把输出用光也算通")
    func emptyReplyPasses() {
        #expect(ModelProbe.outcome(of: ModelError.emptyReply, sentImage: false, seconds: 2) == .passed(seconds: 2))
    }

    @Test("填了 key 之后地址换了来源:不发不存,清掉 key 并说一声", arguments: [0, 1, 2])
    func keyBoundToOrigin(action: Int) async throws {
        let seen = Seen(), wire = Wire()
        let draft = try draft(seen: seen, wire: wire)
        draft.key = "sk-for-zhipu"
        draft.manualName = "m"
        draft.addManual()
        draft.address = "https://api.example.com/v1"
        switch action {
        case 0: await draft.fetch()
        case 1: await draft.test("m")
        default: #expect(draft.prepareSave() == nil)
        }
        #expect(seen.all.isEmpty && wire.drain().isEmpty && keychain.accounts.isEmpty)
        #expect(draft.key.isEmpty)
        #expect(draft.notice == "地址换了,重新填 key")
    }

    @Test("先填 key 后填地址:以地址第一次确认时为准")
    func keyBeforeAddress() throws {
        let draft = try draft("custom")
        draft.key = "sk-early"
        draft.address = "https://a"
        draft.address = "https://api.example.com/v1"
        draft.commitAddress()
        #expect(draft.key == "sk-early")
        draft.address = "https://other.example.com/v1"
        draft.commitAddress()
        #expect(draft.key.isEmpty)
    }

    @Test("地址或 key 一变:计数、通过和没勾上的候选清掉;路上的结果丢掉")
    func staleResults() async throws {
        let draft = try draft()
        draft.key = "sk-ok"
        await draft.fetch()
        draft.setChecked("new-model", true)
        await draft.test("new-model")
        draft.key = "sk-other"
        #expect(draft.fetchState == .idle && draft.tests.isEmpty)
        #expect(draft.visibleModels.map(\.id) == ["new-model"])

        let resolver = ModelKeyResolver(keys: ModelKeyStore(store: keychain), takeEnvironmentKey: { nil })
        let gate = Gate()
        let slow = ProviderDraft(template: try #require(ProviderTemplate.all.first { $0.id == "zhipu" }), keys: resolver, fetching: { _ in
            await gate.wait()
            return (Data(#"{"data":[{"id":"late"}]}"#.utf8), 200)
        })
        slow.key = "sk-ok"
        let task = Task { await slow.fetch() }
        await gate.entered()
        slow.address = "https://api.example.com/v1"
        await gate.open()
        await task.value
        #expect(slow.visibleModels.isEmpty && slow.fetchState == .idle)
    }

    @Test("存着的 key 只在打开与确认地址时读")
    func cachedStoredKey() throws {
        try ModelKeyStore(store: keychain).save("sk-s", for: .default, provider: "p")
        let existing = ModelProvider(id: "p", name: "n", address: ModelEndpoint.defaultText, models: Fixtures.zhipu.models)
        let draft = try draft(provider: existing)
        #expect(draft.hasStoredKey && draft.canSave)
        keychain.readFailure = errSecAuthFailed
        #expect(draft.hasStoredKey)
        draft.address = "https://api.example.com/v1"
        #expect(!draft.hasStoredKey && !draft.canSave)
    }

    private actor Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var arrival: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation {
                waiter = $0
                arrival?.resume()
                arrival = nil
            }
        }

        func entered() async {
            if waiter == nil { await withCheckedContinuation { arrival = $0 } }
        }

        func open() { waiter?.resume() }
    }
}
