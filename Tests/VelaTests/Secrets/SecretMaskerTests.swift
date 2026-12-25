import AgentCore
import EventCore
import Foundation
import Memory
import SecretVault
import Testing
import TestTempRoot
@testable import Vela

/// 密钥与引用的对换(ADR-0040):进模型的换成引用,执行时换回来;真值只用编出来的
@Suite("密钥换引用", .timeLimit(.minutes(1)))
struct SecretMaskerTests {
    private static let token = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv"

    @Test("认出来的换成引用,引用解得回原值;同一个密钥永远是同一个引用")
    func roundTrip() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        #expect(await masker.mask("用这个 key 调一下接口:\(Self.token)") == "用这个 key 调一下接口:⟦secret:1⟧")
        #expect(await masker.mask("还是刚才那个 \(Self.token)") == "还是刚才那个 ⟦secret:1⟧")
        #expect(await masker.value(of: try #require(SecretRef(id: 1))) == Self.token)
        #expect(await masker.mask("没有密钥的一句话") == "没有密钥的一句话")
    }

    @Test("见过的密钥之后单独出现(命令把它打印出来)也换;太短的不拿去全文找")
    func bareValues() async {
        let masker = SecretMasker(vault: InMemoryVault())
        #expect(await masker.mask("退出码 0\nTr0ub4dor") == "退出码 0\nTr0ub4dor")
        _ = await masker.mask("password=Tr0ub4dor-3x")
        #expect(await masker.mask("退出码 0\nTr0ub4dor-3x") == "退出码 0\n⟦secret:1⟧")
    }

    @Test("限度:键=值里的值到 & 为止(网址参数的分界),& 后面那截换不掉;解回来仍拼得成原文")
    func ampersandLimit() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        #expect(await masker.mask("password=Tr0ub4dor&3x") == "password=⟦secret:1⟧&3x")
        #expect(await masker.value(of: try #require(SecretRef(id: 1))) == "Tr0ub4dor")
    }

    @Test("普通的词当过一次密码:别处的同一个词不动,键名也不动,后面真的密码照样认得出")
    func ordinaryWords() async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask(#"{"password": "password"}"#)
        _ = await masker.mask("POSTGRES_PASSWORD=postgres")
        #expect(await masker.mask("帮我连一下 postgres,在 /opt/postgres") == "帮我连一下 postgres,在 /opt/postgres")
        _ = await masker.mask("credentials: us-east-1\ntoken = parts[1]")
        #expect(await masker.mask("部署到 us-east-1,取 parts[1]") == "部署到 us-east-1,取 parts[1]")
        let masked = await masker.mask("password=Hunter22abc\ndb_password: Zx81-real-pw")
        #expect(!masked.contains("Hunter22abc") && !masked.contains("Zx81-real-pw"))
        #expect(masked.hasPrefix("password=⟦secret:") && masked.contains("\ndb_password: ⟦secret:"))
    }

    @Test("见过的值恰好出现在键名里:键名留着,值照样认")
    func valueInsideKeyName() async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("password=api2token")
        let masked = await masker.mask("api2token_password=Zx81-real-pw")
        #expect(masked == "api2token_password=⟦secret:2⟧")
    }

    @Test("短密钥紧贴着别的字也换:命令行参数、JSON 里的 \\n、带颜色的终端输出", arguments: [
        "mysql -uroot -pTr0ub4dor-3x db", #"{"out":"line\nTr0ub4dor-3x"}"#, "\u{1B}[32mTr0ub4dor-3x\u{1B}[0m",
    ])
    func gluedValues(text: String) async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("password=Tr0ub4dor-3x")
        #expect(await masker.mask(text) == text.replacingOccurrences(of: "Tr0ub4dor-3x", with: "⟦secret:1⟧"))
    }

    @Test("已知密钥截短剩下的尾巴:换成占位符")
    func fragments() async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("key \(Self.token)")
        #expect(await masker.mask("文本框=「\(Self.token.suffix(24))」") == "文本框=「\(SecretRedactor.placeholder)」")
    }

    @Test("两条密钥开头一大段相同:各是各的,不被当成对方的一截咬掉")
    func sharedPrefix() async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("password=acme-service-token-prod-01-aaaaaa")
        _ = await masker.mask("password=acme-service-token-prod-02-9f8e7d")
        #expect(await masker.mask("得到 acme-service-token-prod-02-9f8e7d") == "得到 ⟦secret:2⟧")
        #expect(await masker.mask("得到 acme-service-token-prod-01-aaaaaa") == "得到 ⟦secret:1⟧")
    }

    @Test("先认出的那条把后文也算了进去:单说真的那条时照样存得下、用得上")
    func shorterThanKnown() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("DEPLOY_TOKEN=Abcd1234Efgh5678Ijkl90 ./deploy.sh staging")
        let ref = try #require(SecretRef.all(in: await masker.mask("DEPLOY_TOKEN=Abcd1234Efgh5678Ijkl90")).first)
        #expect(await masker.value(of: ref) == "Abcd1234Efgh5678Ijkl90")
    }

    @Test("写盘那一道认得见过的密钥:没有键名、规则认不出的也换掉")
    func diskKnowsSecrets() async {
        let masker = SecretMasker(vault: InMemoryVault())
        let state = #"{"label":"密码","ref":"e3","source":"Tr0ub4dor-3x"}"#
        #expect(masker.redactForDisk(state) == state)
        _ = await masker.mask("password=Tr0ub4dor-3x")
        #expect(masker.redactForDisk(state) == #"{"label":"密码","ref":"e3","source":"⟦secret:1⟧"}"#)
        #expect(masker.redactForDisk("password=N0tSeenYet!") == "password=\(SecretRedactor.placeholder)")
    }

    @Test("写进 JSON 之后多了反斜杠的密钥也认得:走状态块、MCP 返回的都是这副样子", arguments: ["aB3/dE5fG7hI", #"Pa"ss9Word1"#, #"Pa\ss9Word1"#, "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"])
    func jsonEscaped(secret: String) async throws {
        let known = KnownSecrets().adding(secret, try #require(SecretRef(id: 1)))
        let context = ContextState()
        await context.note(refs: [ContextState.KnownRef(ref: "e3", label: "密码", source: secret)])
        let block = known.replacingBare(in: await context.render())
        // 状态块只留前 20 个字:整条的换成引用,截短的换成占位符
        #expect(block.contains(#""source":"\#(secret.count > 20 ? SecretRedactor.placeholder : "⟦secret:1⟧")""#), "\(block)")
        #expect(known.replacingBare(in: "原样 \(secret)") == "原样 ⟦secret:1⟧")
    }

    @Test("后来冒出再多令牌,用户自己的密码也不会被忘掉;用过的同理")
    func bulkDoesNotEvict() async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("password=Tr0ub4dor-3x")
        for round in 0..<6 {
            _ = await masker.mask((0..<50).map { "token=Tk\(round)x\($0)Zq9Wv" }.joined(separator: "\n"))
        }
        #expect(await masker.mask("echo 3: Tr0ub4dor-3x") == "echo 3: ⟦secret:1⟧")
        #expect(masker.redactForDisk("typed Tr0ub4dor-3x") == "typed ⟦secret:1⟧")
    }

    @Test("外来事件里认出的密钥算成批:拆成几百个字符串也挤不掉用户自己的")
    func eventSecretsAreBulk() async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("password=Tr0ub4dor-3x")
        await Self.flood(masker)
        #expect(await masker.mask("echo 3: Tr0ub4dor-3x") == "echo 3: ⟦secret:1⟧")
    }

    /// 外来的 250 个假密钥,分 5 条事件(一条最多记 50 个)
    private static func flood(_ masker: SecretMasker) async {
        for round in 0..<5 {
            let strings = (0..<50).map { JSON.string("password=Zx81-real-pw\(round)x\($0)") }
            _ = await masker.mask(SourceEvent(id: "\(round)", type: "plugin.a", body: .array(strings)))
        }
    }

    @Test("打字、语音、定时事件里认出的是用户自己的:不算成批", arguments: ["input.typed", "input.utterance", "schedule.daily"])
    func ownInputIsNotBulk(type: String) async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask(SourceEvent(id: "a", type: type, body: .string("password=Tr0ub4dor-3x")))
        await Self.flood(masker)
        #expect(await masker.mask("echo: Tr0ub4dor-3x") == "echo: ⟦secret:1⟧")
        // 名单里已经是 200 条不成批的:新打的这条也不能当场被忘掉
        let full = SecretMasker(vault: InMemoryVault())
        for index in 0..<200 { _ = await full.mask("password=Own7-secret-\(index)x") }
        _ = await full.mask(SourceEvent(id: "b", type: type, body: .string("password=Zx81-new-typed")))
        #expect(await !full.mask("echo: Zx81-new-typed").contains("Zx81-new-typed"))
    }

    @Test("一条事件里几百个字符串各带一个密钥:整条最多记 50 个,其余换占位符,事件的文字不进缓存")
    func secretsPerEvent() async throws {
        let vault = InMemoryVault()
        let masker = SecretMasker(vault: vault)
        let strings = (0..<999).map { JSON.string("password=Zx81-real-pw\($0)") }
        let masked = await masker.mask(SourceEvent(id: "1", type: "plugin.a", summary: "x", body: .array(strings)))
        guard case .array(let items) = masked.body else { return }
        #expect(!items.contains { "\($0)".contains("Zx81-real-pw") })
        #expect(try await vault.resolve(#require(SecretRef(id: 50))) != nil)
        #expect(try await vault.resolve(#require(SecretRef(id: 51))) == nil)
        #expect(await masker.cachedCount == 0)
    }

    @Test("撤掉盯着的:之后冒出来不再当密钥;再盯别的照样认")
    func unwatch() async {
        let masker = SecretMasker(vault: InMemoryVault())
        masker.watch("Ab3token-for-plugin-0001")
        _ = await masker.mask("nothing here")
        masker.unwatch("Ab3token-for-plugin-0001")
        #expect(await masker.mask("got Ab3token-for-plugin-0001") == "got Ab3token-for-plugin-0001")
        masker.watch("Cd4token-for-plugin-0002")
        #expect(await masker.mask("got Cd4token-for-plugin-0002") == "got ⟦secret:1⟧")
    }

    @Test("真值与变量写在一起:真值照样换掉", arguments: [
        #"PASSWORD="Real9secret-$VELA_SECRET_1""#, #"{"password": "Real9secret words $VELA_SECRET_1"}"#,
        "-----BEGIN OPENSSH PRIVATE KEY-----\nReal9secret\n$VELA_SECRET_1",
    ])
    func variableBesideSecret(text: String) async {
        #expect(!(await SecretMasker(vault: InMemoryVault()).mask(text)).contains("Real9secret"))
    }

    @Test("一份输出里几千个令牌:只存前面几十条,其余换占位符,没有一条漏出去,也不拖住别人", .timeLimit(.minutes(1)))
    func manyTokens() async throws {
        let vault = InMemoryVault()
        let masker = SecretMasker(vault: vault)
        let tokens = (0..<3_000).map { "Tk\($0)x\(String($0 &* 7_919, radix: 36))Zq9" }
        let masked = await masker.mask(tokens.map { "GET /a token=\($0) status=200" }.joined(separator: "\n"))
        #expect(!masked.contains("Zq9"))
        #expect(try await vault.resolve(#require(SecretRef(id: 50))) != nil)
        #expect(try await vault.resolve(#require(SecretRef(id: 51))) == nil)
    }

    @Test("脚本里取环境变量的写法不是密钥", arguments: [#"token = "$VELA_SECRET_1""#, #"password="${VELA_SECRET_12}""#])
    func variableIsNotSecret(text: String) async {
        #expect(await SecretMasker(vault: InMemoryVault()).mask(text) == text)
    }

    @Test("已经是引用的原样留着:不再存一条,紧跟着字也不拆坏", arguments: [
        "把 ⟦secret:7⟧,下午三点前配好", "password=⟦secret:7⟧", "API Key: ⟦secret:12345678⟧", #"{"token":"⟦secret:7⟧"}"#,
        "Authorization: Bearer ⟦secret:7⟧",
    ])
    func leavesReferences(text: String) async {
        let vault = InMemoryVault()
        #expect(await SecretMasker(vault: vault).mask(text) == text)
        #expect((try? await vault.resolve(SecretRef(id: 1)!)) == .some(nil))
        // 落盘抹除也不碰:记录里留着引用,切回旧对话才解得开
        #expect(SecretRedactor.redact(text) == text)
    }

    @Test("值里夹着另一个密钥:里外都换掉,解回来是完整原文")
    func nested() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("password=An0therOne!") // 占掉 1 号:里外两个号不能靠凑巧对上
        let masked = await masker.mask(#"PASSPHRASE="correct \#(Self.token) staple""#)
        #expect(!masked.contains("sk-ant"))
        let ref = try #require(SecretRef.all(in: masked).first)
        #expect(await masker.value(of: ref) == "correct \(Self.token) staple")
    }

    private struct BrokenVault: SecretVault {
        struct Broken: Error {}
        func store(_ secret: String, label: String) async throws -> SecretRef { throw Broken() }
        func storePermanent(_ secret: String, label: String) async throws -> SecretRef { throw Broken() }
        func resolve(_ ref: SecretRef) async throws -> String? { throw Broken() }
        func delete(_ ref: SecretRef) async throws {}
        func deleteAll(in scope: SecretScope) async throws {}
    }

    @Test("金库存不进去:换成占位符,真值照样不出去")
    func vaultFailure() async {
        let masked = await SecretMasker(vault: BrokenVault()).mask("key 是 \(Self.token)")
        #expect(masked == "key 是 \(SecretRedactor.placeholder)")
    }

    @Test("同时认出同一个密钥:只认一个引用")
    func concurrent() async {
        let masker = SecretMasker(vault: InMemoryVault())
        let masked = await withTaskGroup(of: String.self) { group in
            for _ in 0..<20 { group.addTask { await masker.mask("key \(Self.token)") } }
            return await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        #expect(masked.count == 1)
    }

    @Test("重启之后(同一个计数文件、内存清空):旧引用解不开,新密钥接着往上发号,不会占旧号")
    func numbersSurviveRestart() async throws {
        let file = TestTempRoot.url.appending(path: "secret-counter-" + UUID().uuidString)
        let before = SecretMasker(vault: KeychainVault(store: SessionSecretStore(counterFile: file)))
        #expect(await before.mask("key \(Self.token)") == "key ⟦secret:1⟧")

        let after = SecretMasker(vault: KeychainVault(store: SessionSecretStore(counterFile: file)))
        #expect(await after.value(of: try #require(SecretRef(id: 1))) == nil)
        #expect(await after.mask("password=An0therOne!") == "password=⟦secret:2⟧")
        // 盘上只有序号,没有真值
        #expect(try String(contentsOf: file, encoding: .utf8) == "2")
    }

    @Test("计数文件坏了:不从头发号,换成占位符")
    func brokenCounter() async throws {
        let file = TestTempRoot.url.appending(path: "secret-counter-" + UUID().uuidString)
        try Data("坏的".utf8).write(to: file)
        let masker = SecretMasker(vault: KeychainVault(store: SessionSecretStore(counterFile: file)))
        #expect(await masker.mask("key \(Self.token)") == "key \(SecretRedactor.placeholder)")
    }
}

/// 发给模型的那一份请求
@Suite("发给模型之前换掉密钥", .timeLimit(.minutes(1)))
struct MaskingModelTests {
    private static let token = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv"

    private final class Recorder: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ModelRequest] = []
        var requests: [ModelRequest] { lock.withLock { seen } }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            lock.withLock { seen.append(request) }
            return AsyncThrowingStream { $0.yield(.textDelta("好")); $0.yield(.done(AssistantMessage(text: "好"))); $0.finish() }
        }
    }

    private struct Failing: LanguageModel {
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            AsyncThrowingStream { $0.finish(throwing: ContextWindowExceeded(detail: "太长")) }
        }
    }

    @Test("每一处文字都换:系统提示词、用户的话、观察、回复与调用参数、思考、工具结果、尾部状态;别的原样")
    func everyField() async throws {
        let secret = "key=\(Self.token)"
        let recorder = Recorder()
        let model = MaskingModel(inner: recorder, masker: SecretMasker(vault: InMemoryVault()))
        let call = ToolCall(
            id: "c1",
            name: "type_text",
            arguments: .object(["text": .string(secret), "deep": .array([.object(["a": .string(secret)])]), "n": .number(3)])
        )
        let image = Data([1, 2])
        let reply = try await model.complete(ModelRequest(
            system: "系统 \(secret)",
            items: [.user(secret), .observation(Observation(text: secret, imageJPEG: image, capturedAt: 9)),
                    .assistant(AssistantMessage(text: secret, calls: [call], reasoning: secret)),
                    .toolResult(callID: "c1", name: "type_text", result: ToolResult(ok: false, detail: secret, image: image, effect: .uncertain))],
            tools: [ToolSpec(name: "look", description: "看", parameters: [])], runtimeContext: "状态 \(secret)"))

        #expect(reply.text == "好")
        let sent = try #require(recorder.requests.first)
        #expect(!"\(sent)".contains("sk-ant"))
        #expect(sent.items.count == 4)
        #expect(sent.items[0] == .user("key=⟦secret:1⟧"))
        #expect(sent.items[1] == .observation(Observation(text: "key=⟦secret:1⟧", imageJPEG: image, capturedAt: 9)))
        guard case .assistant(let message) = sent.items[2] else { Issue.record("不是回复"); return }
        #expect(message.calls.first?.arguments == .object([
            "text": .string("key=⟦secret:1⟧"),
            "deep": .array([.object(["a": .string("key=⟦secret:1⟧")])]),
            "n": .number(3)
        ]))
        #expect(message.reasoning == "key=⟦secret:1⟧")
        #expect(sent.items[3] == .toolResult(
            callID: "c1",
            name: "type_text",
            result: ToolResult(ok: false, detail: "key=⟦secret:1⟧", image: image, effect: .uncertain)
        ))
        #expect(sent.tools.map(\.name) == ["look"])
        #expect(sent.runtimeContext == "状态 key=⟦secret:1⟧\n" + MaskingModel.note)
    }

    @Test("后面才认出来的密钥,前面单独出现的那处也换掉;事件的摘要与正文同理")
    func discoveredLater() async throws {
        let recorder = Recorder()
        let masker = SecretMasker(vault: InMemoryVault())
        _ = try await MaskingModel(inner: recorder, masker: masker).complete(ModelRequest(
            system: "", items: [.user("用 Zx81-real-pw 登录"), .user("password: Zx81-real-pw")]))
        #expect(!"\(try #require(recorder.requests.first).items)".contains("Zx81-real-pw"))
        let event = await SecretMasker(vault: InMemoryVault()).mask(SourceEvent(
            id: "a", type: "input.typed", summary: "用 Zx81-real-pw 登录", body: .object(["text": .string("password: Zx81-real-pw")])))
        #expect(event.summary == "用 ⟦secret:1⟧ 登录")
    }

    @Test("没有密钥的请求一个字都不动,也不多加说明")
    func untouched() async throws {
        let recorder = Recorder()
        let request = ModelRequest(system: "你是 Vela", items: [.user("今天天气怎么样")], runtimeContext: nil)
        _ = try await MaskingModel(inner: recorder, masker: SecretMasker(vault: InMemoryVault())).complete(request)
        #expect(recorder.requests == [request])
    }

    @Test("里面的客户端报的错原样抛出来:上下文超长还认得出")
    func errorsPassThrough() async {
        await #expect(throws: ContextWindowExceeded(detail: "太长")) {
            _ = try await MaskingModel(inner: Failing(), masker: SecretMasker(vault: InMemoryVault()))
                .complete(ModelRequest(system: "", items: []))
        }
    }
}

/// 屏幕上看得见的密钥:观察在入账之前就换掉,会话记录里没有真值
@Suite("屏幕观察换掉密钥", .timeLimit(.minutes(1)))
struct MaskingSensorTests {
    private struct Screen: Sensing {
        let text: String
        func observe() async -> Observation { Observation(text: text, imageJPEG: Data([7]), capturedAt: 3) }
    }

    @Test("打进输入框的密码,下一步观察里是引用;图与时刻原样")
    func observation() async {
        let masker = SecretMasker(vault: InMemoryVault())
        _ = await masker.mask("登录密码是 Tr0ub4dor-3x")
        let seen = await MaskingSensor(inner: Screen(text: "[3] 文本框=「Tr0ub4dor-3x」"), masker: masker).observe()
        #expect(seen == Observation(text: "[3] 文本框=「⟦secret:1⟧」", imageJPEG: Data([7]), capturedAt: 3))
    }
}
