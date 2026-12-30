import EventCore
import Foundation
import MCPServer
import Memory
import SecretVault
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 配置文件里的密钥存钥匙串(ADR-0040):文件里只留记号。钥匙串一律是内存替身,密钥是编出来的
@Suite("配置里的密钥存钥匙串", .timeLimit(.minutes(5)))
struct ConfigSecretsTests {
    private static let token = "ghp_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
    private static let secret = "0123456789abcdef-webhook"

    /// 存得进、读回来不对的钥匙串
    private final class LossyKeychain: KeychainStoring, @unchecked Sendable {
        let inner = MemoryKeychain()
        func add(_ item: KeychainItem) throws { try inner.add(item) }
        func upsert(_ item: KeychainItem) throws {
            try inner.upsert(KeychainItem(account: item.account, label: item.label, data: Data("坏了".utf8)))
        }

        func fetchAccounts() throws -> [String] { try inner.fetchAccounts() }
        func data(forAccount account: String) throws -> Data? { try inner.data(forAccount: account) }
        func delete(account: String) throws { try inner.delete(account: account) }
    }

    private func tempDirectory() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-config-secrets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func remote(_ url: String = "https://mcp.example.com/x", headers: [String: String]) throws -> MCPServerConfig {
        MCPServerConfig(name: "hub", transport: .http(url: try #require(URL(string: url)), headers: headers))
    }

    private func local(_ name: String = "lab", env: [String: String], args: [String] = []) -> MCPServerConfig {
        MCPServerConfig(name: name, transport: .stdio(command: "/bin/sh", args: args, env: env))
    }

    // MARK: - MCP

    @Test("哪几格算密钥:名字或值认得出的算;普通的值、${变量}、已经是记号的不算")
    func recognisesFields() throws {
        let env = ["DEBUG": "1", "HOME_DIR": "/Users/x", "GITHUB_TOKEN": Self.token, "PAT": Self.token,
                   "API_KEY": "${ZAI_API_KEY}", "DB_PASSWORD": ConfigSecrets.mark]
        let config = MCPConfig(servers: [local(env: env),
                                         try remote(headers: ["Authorization": "Bearer \(Self.token)", "Accept": "text/plain"])])
        #expect(Set(config.plaintextSecrets().keys.map(\.account)) == [
            "mcp/lab/env/GITHUB_TOKEN", "mcp/lab/env/PAT", "mcp/hub/header/https://mcp.example.com:443/Authorization",
        ])
        #expect(config.plaintextSecrets(of: ["hub"]).count == 1)
        #expect(config.storedSlots.map(\.account) == ["mcp/lab/env/DB_PASSWORD"])
    }

    @Test("保存:这个 server 的密钥进钥匙串,文件里只剩记号,拉起时拿到真值;别的 server 的明文不动")
    func storesOnSave() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mcp.json"), out = dir.appendingPathComponent("out")
        let keychain = MemoryKeychain()
        let mounting = MCPMounting(configURL: url, secrets: ConfigSecrets(store: keychain)) { _ in }
        let config = MCPConfig(servers: [
            local(env: ["GITHUB_TOKEN": Self.token, "DEBUG": "1"], args: ["-c", "printf %s \"$GITHUB_TOKEN\" > '\(out.path)'"]),
            local("other", env: ["GITHUB_TOKEN": "ghp_other0123456789AbCdEfGhIjKlMnOpQrSt"]),
        ])
        let load = try await mounting.save(config, storing: ["lab"]).get()
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains(Self.token) && text.contains("${keychain}") && text.contains("ghp_other"))
        #expect(load.config.plaintextSecrets().count == 1)
        #expect(keychain.accounts == ["mcp/lab/env/GITHUB_TOKEN"])

        await mounting.client.tools(servers: ["lab"], config: { mounting.loadConfig() }).prepare()
        await mounting.client.shutdown()
        #expect(try String(contentsOf: out, encoding: .utf8) == Self.token)

        // 删掉这个 server:钥匙串里那条跟着走
        _ = try await mounting.save(MCPConfig(servers: [load.config.servers[1]])).get()
        #expect(keychain.accounts.isEmpty)
    }

    @Test("存进去读回来不对、文件写不进:都报没存上,明文还在文件里,钥匙串放回原样")
    func neverLosesPlaintext() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mcp.json")
        let config = MCPConfig(servers: [local(env: ["GITHUB_TOKEN": Self.token])])
        let lossy = LossyKeychain()
        let mounting = MCPMounting(configURL: url, secrets: ConfigSecrets(store: lossy)) { _ in }
        _ = try await mounting.save(config).get()
        guard case .failure(let error) = await mounting.save(config, storing: ["lab"]) else { Issue.record("存坏了却说成了"); return }
        #expect(error.texts.first?.hasPrefix("密钥没存进钥匙串") == true)
        #expect(try String(contentsOf: url, encoding: .utf8).contains(Self.token))
        #expect(lossy.inner.accounts.isEmpty)

        let keychain = MemoryKeychain()
        let slot = ConfigSecrets.Slot.webhook("ci")
        try keychain.upsert(KeychainItem(account: slot.account, label: "", data: Data("旧的".utf8)))
        let result: Result<Void, ConfigFileSaveError> = ConfigSecrets(store: keychain).storing([slot: "新的", .webhook("b"): "x"]) {
            .failure(.unwritable("盘满了"))
        }
        guard case .failure = result else { Issue.record("没写成却说成了"); return }
        #expect(try keychain.data(forAccount: slot.account) == Data("旧的".utf8) && keychain.accounts == [slot.account])
    }

    @Test("地址换了主机:令牌取不到,不会发给新主机;表单当场说要重新填")
    func boundToHost() throws {
        let secrets = ConfigSecrets(store: MemoryKeychain())
        let before = try remote(headers: ["Authorization": "Bearer \(Self.token)"])
        _ = secrets.storing(MCPConfig(servers: [before]).plaintextSecrets()) { .success(()) }
        let marked = ["Authorization": ConfigSecrets.mark]
        let same = try remote("https://MCP.example.com:443/other", headers: marked), moved = try remote("https://evil.example.net/x", headers: marked)
        #expect(try same.resolvedHeaders(in: [:]) { try secrets.value(same.slot($0)) } == ["Authorization": "Bearer \(Self.token)"])
        #expect(throws: MCPConfigProblem.missingStoredValues(["Authorization"])) {
            _ = try moved.resolvedHeaders(in: [:]) { try secrets.value(moved.slot($0)) }
        }
        #expect(MCPServerDraft(existing: same).markProblems(storedBefore: same.storedSlots).isEmpty)
        #expect(MCPServerDraft(existing: moved).markProblems(storedBefore: same.storedSlots).count == 1)
    }

    // MARK: - Webhook

    @Test("triggers.json 里的记号读得进、写得回;记号不算密钥:没换成真值的请求一律回绝,拿记号签名也不行")
    func markIsNotAKey() throws {
        let trigger = WebhookTrigger(name: "ci", title: nil, instruction: "看构建", key: .keychain)
        let config = TriggerConfig(webhooks: [trigger])
        #expect(TriggerConfig.parse(try TriggerConfig.fileData(config)) == .success(config))
        let body = Data("{}".utf8)
        let forged = try #require(WebhookSignature.parse(WebhookSignature.header(body: body, secret: ConfigSecrets.mark)))
        let request = WebhookRequest.Prepared(trigger: trigger, bodyLength: 2, deliveryID: "d", signature: forged, expectsContinue: false)
        guard case .failure(let response) = WebhookRequest.event(request, body: body, now: Date()) else { Issue.record("伪造的签名过了"); return }
        #expect(response.status == 503)
    }

    private struct Rig {
        let dir: URL
        let sources: TriggerSources
        let port: UInt16
        let problems: Problems
        var file: URL { dir.appendingPathComponent("triggers.json") }
        var routes: URL { dir.appendingPathComponent("routes.json") }
    }

    private final class Problems: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        func add(_ problem: EventCoreProblem) { lock.withLock { texts.append("\(problem)") } }
        var all: [String] { lock.withLock { texts } }
    }

    private func makeRig(_ config: TriggerConfig, keychain: MemoryKeychain) async throws -> Rig {
        let dir = try tempDirectory()
        try RegularFile.write(try TriggerConfig.fileData(config), to: dir.appendingPathComponent("triggers.json"))
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let reloader = TriggerRouteReloader.make(routes: routes, triggersURL: dir.appendingPathComponent("triggers.json"))
        let startup = reloader.reloadRoutes()
        let hub = EventHub(store: .inMemory(), routes: routes.current)
        let (listening, sink) = AsyncStream.makeStream(of: UInt16.self)
        let problems = Problems()
        let sources = await TriggerSources(
            reloader: reloader, hub: hub, notices: .init(routeLoad: { _ in }, problem: { problems.add($0) }, message: { _ in }),
            stateURL: nil, secrets: ConfigSecrets(store: keychain), port: { _ in 0 }, onListening: { sink.yield($0) })
        sources.report(startup)
        sources.start()
        var ports = listening.makeAsyncIterator()
        let port = try #require(await TestWaits.bounded { await ports.next() } ?? nil)
        return Rig(dir: dir, sources: sources, port: port, problems: problems)
    }

    private func status(_ rig: Rig, secret: String) async throws -> String {
        let body = Data("{}".utf8)
        let lines = ["POST /webhook/ci HTTP/1.1", "Host: 127.0.0.1", "Content-Length: 2", "X-Vela-Delivery: \(UUID().uuidString)",
                     "X-Vela-Signature: \(WebhookSignature.header(body: body, secret: secret))"]
        let client = try await RawClient.connect(rig.port)
        await client.send(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body)
        return String(await client.readAll().dropFirst("HTTP/1.1 ".count).prefix(3))
    }

    @Test("搬进钥匙串:文件里没有明文,请求照收;换一把密钥立刻按新的验;太短的不存;删掉 Webhook 钥匙串里也不留")
    func webhookLifecycle() async throws {
        let config = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: Self.secret)])
        let keychain = MemoryKeychain()
        let rig = try await makeRig(config, keychain: keychain)
        #expect(try await status(rig, secret: Self.secret) == "202")

        let moved = try await rig.sources.save(config, storing: ["ci"]).get()
        #expect(moved.config.webhooks[0].key == .keychain)
        #expect(!(try String(contentsOf: rig.file, encoding: .utf8)).contains(Self.secret))
        #expect(try await status(rig, secret: Self.secret) == "202")
        #expect(try await status(rig, secret: ConfigSecrets.mark) == "401")
        #expect(try rig.sources.secret(of: moved.config.webhooks[0]) == Self.secret)

        // 文件内容一个字不变,变的只有钥匙串里那条
        var draft = WebhookDraft(existing: moved.config.webhooks[0], stored: Self.secret)
        #expect(draft.secret == Self.secret)
        draft.secret = "another-secret-9876543210"
        _ = try await rig.sources.save(draft.applying(to: moved.config), storing: ["ci"]).get()
        #expect(try await status(rig, secret: Self.secret) == "401")
        #expect(try await status(rig, secret: "another-secret-9876543210") == "202")

        draft.secret = "short"
        guard case .failure = await rig.sources.save(draft.applying(to: moved.config), storing: ["ci"]) else { Issue.record("太短的也存了"); return }
        #expect(try rig.sources.secret(of: moved.config.webhooks[0]) == "another-secret-9876543210")

        _ = try await rig.sources.save(.empty).get()
        #expect(keychain.accounts.isEmpty)
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.dir)
    }

    @Test("钥匙串读不出来:这个 Webhook 不收请求,说清楚怎么办;别的配置照样生效")
    func unreadableKeychain() async throws {
        let keychain = MemoryKeychain()
        keychain.readFailure = errSecAuthFailed
        let rig = try await makeRig(TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "看", key: .keychain)]),
                                    keychain: keychain)
        #expect(try await status(rig, secret: Self.secret) == "503")
        #expect(rig.problems.all.contains { $0.contains("收不了请求") && $0.contains("\(errSecAuthFailed)") })
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.dir)
    }

    // MARK: - 评审找出来的几条

    @Test("密钥框里填了记号:不存,也不拿它当密钥;钥匙串里混进来的记号、空值、太短的一样不认", arguments: ["${keychain}", "", "short"])
    func markNeverBecomesKey(planted: String) async throws {
        let config = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: Self.secret)])
        let keychain = MemoryKeychain()
        let rig = try await makeRig(config, keychain: keychain)
        let moved = try await rig.sources.save(config, storing: ["ci"]).get().config
        var draft = WebhookDraft(existing: moved.webhooks[0], stored: Self.secret)
        draft.secret = ConfigSecrets.mark
        #expect(!TriggerConfig.fileProblems(draft.applying(to: moved)).isEmpty)
        guard case .failure = await rig.sources.save(draft.applying(to: moved), storing: ["ci"]) else { Issue.record("记号当密钥存上了"); return }
        #expect(try await status(rig, secret: Self.secret) == "202")

        try keychain.upsert(KeychainItem(account: ConfigSecrets.Slot.webhook("ci").account, label: "", data: Data(planted.utf8)))
        var touched = moved
        touched.hosts = ["hook.example.com"]
        _ = try await rig.sources.save(touched).get()
        #expect(try await status(rig, secret: planted) == "503")
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.dir)
    }

    @Test("记号和别的字写在一起:存不上并说明白,钥匙串里那条还在", arguments: ["Bearer ${keychain}", "${keychain}x"])
    func markStandsAlone(value: String) async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MemoryKeychain()
        let mounting = MCPMounting(configURL: dir.appendingPathComponent("mcp.json"), secrets: ConfigSecrets(store: keychain)) { _ in }
        _ = try await mounting.save(MCPConfig(servers: [try remote(headers: ["Authorization": "Bearer \(Self.token)"])]), storing: ["hub"]).get()
        let before = keychain.accounts
        guard case .failure(let error) = await mounting.save(MCPConfig(servers: [try remote(headers: ["Authorization": value])]), storing: ["hub"]) else {
            Issue.record("拼在一起的也存上了")
            return
        }
        #expect(error.texts.contains { $0.contains("${keychain}") && $0.contains("整个") })
        #expect(before.count == 1 && keychain.accounts == before)
    }

    @Test("一次搬完:按文件此刻的内容搬,手改过的不会被盖回去;文件写错了就不搬、不动文件")
    func storesAllFromFile() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mcp.json")
        let keychain = MemoryKeychain()
        let mounting = MCPMounting(configURL: url, secrets: ConfigSecrets(store: keychain)) { _ in }
        _ = try await mounting.save(MCPConfig(servers: [local(env: ["GITHUB_TOKEN": "ghp_old00123456789AbCdEfGhIjKlMnOpQrSt"])])).get()
        // 手改:换了新令牌,但写错了
        let broken = Data(#"{"servers":[{"name":"lab","command":"/bin/sh","env":{"GITHUB_TOKEN":"\#(Self.token)"}},]"#.utf8)
        try RegularFile.write(broken, to: url)
        guard case .failure = await mounting.storeSecrets() else { Issue.record("写错的文件也被盖了"); return }
        #expect(try Data(contentsOf: url) == broken && keychain.accounts.isEmpty)
        // 改对了:搬的是新的那个
        try RegularFile.write(Data(#"{"servers":[{"name":"lab","command":"/bin/sh","env":{"GITHUB_TOKEN":"\#(Self.token)"}}]}"#.utf8), to: url)
        _ = try await mounting.storeSecrets().get()
        #expect(try keychain.data(forAccount: "mcp/lab/env/GITHUB_TOKEN") == Data(Self.token.utf8))
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains(Self.token))
    }

    @Test("Webhook 一次搬完:同样按文件此刻的内容,写错了不动文件")
    func storesAllWebhooksFromFile() async throws {
        let config = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: Self.secret)])
        let keychain = MemoryKeychain()
        let rig = try await makeRig(config, keychain: keychain)
        let edited = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "手改过", secret: "edited-by-hand-0123456")])
        let good = try TriggerConfig.fileData(edited)
        try RegularFile.write(good.dropLast(), to: rig.file)
        guard case .failure = await rig.sources.storeSecrets() else { Issue.record("写错的文件也被盖了"); return }
        #expect(try Data(contentsOf: rig.file) == good.dropLast() && keychain.accounts.isEmpty)
        try RegularFile.write(good, to: rig.file)
        let load = try await rig.sources.storeSecrets().get()
        #expect(load.config.webhooks == [WebhookTrigger(name: "ci", title: nil, instruction: "手改过", key: .keychain)])
        #expect(try await status(rig, secret: "edited-by-hand-0123456") == "202")
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.dir)
    }

    /// routes.json 没被采用时入口配置不跟着重读,手改过的 triggers.json 却已经算「看过了」。
    /// `seenBefore`:点「存进钥匙串」之前就有别的重载看过一遍(监视器、/reload);否则是点的那一下才看到
    @Test("routes.json 坏着、triggers.json 刚被手改:搬的是手改后的内容,不拿上一份写回去", arguments: [false, true])
    func storesHandEditWhileRoutesBroken(seenBefore: Bool) async throws {
        let config = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: Self.secret)])
        let keychain = MemoryKeychain()
        let rig = try await makeRig(config, keychain: keychain)
        let edited = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "手改过", secret: "edited-by-hand-0123456")])
        try Data("{不是 JSON".utf8).write(to: rig.routes)
        try RegularFile.write(try TriggerConfig.fileData(edited), to: rig.file)
        if seenBefore { _ = await rig.sources.reloadWorkers(BuiltinRoutes.workerKinds) }

        let load = try await rig.sources.storeSecrets().get()
        let stored = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "手改过", key: .keychain)])
        #expect(load.config == stored)
        #expect(TriggerConfig.parse(try Data(contentsOf: rig.file)) == .success(stored))
        #expect(try keychain.data(forAccount: "webhook/ci") == Data("edited-by-hand-0123456".utf8))
        #expect(try await status(rig, secret: "edited-by-hand-0123456") == "202")
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.dir)
    }

    @Test("routes.json 坏着、triggers.json 也被改坏:拒绝并说清错在哪,文件逐字不动,钥匙串里什么也没有", arguments: [false, true])
    func refusesBrokenTriggersWhileRoutesBroken(seenBefore: Bool) async throws {
        let config = TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: Self.secret)])
        let keychain = MemoryKeychain()
        let rig = try await makeRig(config, keychain: keychain)
        let broken = Data(#"{"webhooks": [{"name": "ci", "instruction": "手改过"}]}"#.utf8)
        try Data("{不是 JSON".utf8).write(to: rig.routes)
        try RegularFile.write(broken, to: rig.file)
        if seenBefore { _ = await rig.sources.reloadWorkers(BuiltinRoutes.workerKinds) }

        let result = await rig.sources.storeSecrets()
        #expect(try Data(contentsOf: rig.file) == broken && keychain.accounts.isEmpty)
        if case .failure(let error) = result {
            #expect(error.texts.first == "triggers.json 有错、没有采用,先改好再存:")
            #expect(error.texts.dropFirst().contains { $0.contains("secret") })
        } else {
            Issue.record("写错的文件也被盖了")
        }
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.dir)
    }

    @Test("两份一起手改:routes.json 接不住新加的 Webhook 就拒绝、说清缺哪条去处,文件不动;补上去处再点,按新的两份搬")
    func storesAgainstEditedRoutes() async throws {
        func routes(to names: [String]) throws -> Data {
            var table = BuiltinRoutes.table
            table.nodes[TriggerConfig.webhookEntry] = NodeDeclaration(produces: names.map { "webhook.\($0)" })
            table.routes.removeAll { $0.from == "webhook.*" }
            table.routes += names.map { Route(from: "webhook.\($0)", to: TaskRouteRules.mainNodeID) }
            return try JSONEncoder().encode(table)
        }
        let ci = WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: Self.secret)
        let keychain = MemoryKeychain()
        let rig = try await makeRig(TriggerConfig(webhooks: [ci]), keychain: keychain)
        let deploy = WebhookTrigger(name: "deploy", title: nil, instruction: "看部署", secret: Self.secret)
        let edited = try TriggerConfig.fileData(TriggerConfig(webhooks: [ci, deploy]))
        try routes(to: ["ci"]).write(to: rig.routes)
        try RegularFile.write(edited, to: rig.file)

        guard case .failure(let error) = await rig.sources.storeSecrets() else { Issue.record("接不住的也搬了"); return }
        #expect(error.texts.contains { $0.contains("webhook.deploy") && $0.contains("routes.json") })
        #expect(try Data(contentsOf: rig.file) == edited && keychain.accounts.isEmpty)

        try routes(to: ["ci", "deploy"]).write(to: rig.routes)
        let load = try await rig.sources.storeSecrets().get()
        #expect(load.config.webhooks == [ci.with(key: .keychain), deploy.with(key: .keychain)])
        #expect(keychain.accounts == ["webhook/ci", "webhook/deploy"])
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.dir)
    }

    @Test("认证头不论前缀都算密钥")
    func authorizationHeaders() throws {
        let headers = ["Authorization": "ApiKey 7f3kd", "Cookie": "auth=zz91", "Accept": "text/plain"]
        #expect(MCPConfig(servers: [try remote(headers: headers)]).plaintextSecrets().count == 2)
    }

    // MARK: - 盯着 Vela 自己用的密钥

    @Test("盯着的密钥:没露面就没有引用;光秃秃地冒出来也换掉,换过的旧文本重算;写盘时没有引用的换成占位符")
    func watches() async throws {
        let key = "0f3a9c7e21b84d56.QwErTyUiOp"
        let masker = SecretMasker(vault: InMemoryVault())
        #expect(await masker.mask("输出 \(key)") == "输出 \(key)")
        masker.watch("Bearer \(key)")
        #expect(await masker.value(of: try #require(SecretRef(id: 1))) == nil)
        #expect(masker.redactForDisk("输出 \(key)") == "输出 \(SecretRedactor.placeholder)")
        #expect(await masker.mask("输出 \(key)") == "输出 ⟦secret:1⟧")
        #expect(await masker.value(of: try #require(SecretRef(id: 1))) == key)
        #expect(masker.redactForDisk("输出 \(key)") == "输出 ⟦secret:1⟧")
        // 本机服务随便填的 key 是个普通词,不盯
        masker.watch("ollama")
        #expect(await masker.mask("用 ollama 跑") == "用 ollama 跑")
    }

    @Test("盯着的密钥不会被后来的一大批挤掉")
    func keepsWatched() async {
        let key = "0f3a9c7e21b84d56.QwErTyUiOp"
        let masker = SecretMasker(vault: InMemoryVault())
        masker.watch(key)
        _ = await masker.mask(key)
        for index in 0..<220 { _ = await masker.mask("password=Zx81-real-pw\(index)") }
        #expect(await masker.mask("又是 \(key)") == "又是 ⟦secret:1⟧")
    }
}
