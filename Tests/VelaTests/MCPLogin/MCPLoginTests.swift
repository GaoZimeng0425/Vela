import AgentCore
import Foundation
import Testing
import TestWaits
@testable import MCPServer
@testable import Vela

/// 远程 MCP 的网页登录(ADR-0018「实施记录:远程 server 的网页登录」),从接线这一层走全程。
/// 授权服务、MCP server 是本机回环上的假服务,浏览器是替身,钥匙串在内存里;令牌都是编的
@Suite("MCP 网页登录", .timeLimit(.minutes(5)))
struct MCPLoginTests {
    private let account = "mcp/lab/login/"
    /// 等它到时限的那几条用的登录时限:到时限之前要走完前几步,整套一起跑时一步就可能要一两秒
    private static let shortLimit: Duration = .seconds(5)

    private func rig(_ browser: FakeBrowser = FakeBrowser(), headers: [String: String] = [:], loginTimeout: Duration = .seconds(30),
                     _ change: (inout LoginWorld.Quirks) -> Void = { _ in }) async throws -> MCPLoginRig {
        let world = try await LoginWorld.start()
        var quirks = LoginWorld.Quirks()
        change(&quirks)
        world.quirks = quirks
        return try MCPLoginRig(world: world, browser: browser, headers: headers, loginTimeout: loginTimeout)
    }

    // MARK: 走通

    @Test("全程:没登录时工具挂不上、说要登录、不开浏览器;点登录后授权、换令牌,agent 列得到也调得了")
    func fullTrip() async throws {
        let rig = try await rig()
        #expect(await rig.state() == .unknown)
        var tools = await rig.agentTools()
        #expect(tools.specs.isEmpty)
        #expect(rig.notices.all == ["MCP server「lab」还没登录,要在设置的「Agent 配置」里点它那一行的「登录」"])
        #expect(rig.facts.all.first?.contains("在用户登录之前用不了") == true)
        #expect(await rig.state() == .loggedOut)
        #expect(rig.browser.opened.isEmpty && rig.world.service.requests("POST", "/register").isEmpty)

        try await rig.mounting.logIn("lab").get()
        #expect(await rig.state() == .loggedIn)
        #expect(rig.browser.opened.count == 1)
        let registered = try #require(rig.world.service.requests("POST", "/register").first?.json)
        let port = try #require(rig.browser.callbackPort)
        #expect(registered["redirect_uris"] as? [String] == ["http://127.0.0.1:\(port)/callback"])
        #expect(registered["client_name"] as? String == "Vela")
        #expect(await TestWaits.until { !rig.browser.pages.isEmpty })
        #expect(rig.browser.pages.first?.contains("回到 Vela") == true)
        #expect(await TestWaits.until { !FakeBrowser.isListening(port) })

        tools = await rig.agentTools()
        #expect(tools.specs.map(\.name) == ["mcp__lab__echo"])
        #expect(try await rig.echo(tools) == ToolResult(ok: true, detail: "echo 回话"))
        #expect(rig.browser.opened.count == 1)
        await rig.close()
    }

    @Test("握手不要令牌、调工具才要的 server:agent 得到要登录的说明,登录之后就能调")
    func asksOnlyForCalls() async throws {
        let rig = try await rig { $0.asksOnlyForCalls = true }
        let tools = await rig.agentTools()
        #expect(tools.specs.map(\.name) == ["mcp__lab__echo"])
        #expect(await rig.state() == .notNeeded)
        let refused = try await rig.echo(tools)
        #expect(!refused.ok && refused.effect == nil && refused.detail.contains("要用户来做"))
        #expect(await rig.state() == .loggedOut && rig.browser.opened.isEmpty)

        try await rig.mounting.logIn("lab").get()
        #expect(try await rig.echo(tools).ok)
        await rig.close()
    }

    @Test("等着登录的也退避:连着来的几次(钩子每次都会来)不反复去敲 server;登录好了马上能用")
    func backsOff() async throws {
        struct Frozen: SessionClock { let now = ContinuousClock.now }
        let rig = try MCPLoginRig(world: try await .start(), clock: Frozen())
        _ = await rig.agentTools()
        let knocks = rig.world.server.requests.count
        for _ in 0..<3 { #expect(try await rig.echo(await rig.agentTools()).detail.contains("还没登录")) }
        #expect(rig.world.server.requests.count == knocks)

        try await rig.mounting.logIn("lab").get()
        #expect(try await rig.echo(await rig.agentTools()).ok)
        await rig.close()
    }

    // MARK: 续期

    @Test("令牌过期了自动续,agent 看不出来;不再开浏览器。续期用的是登录时注册的那个编号", arguments: [true, false])
    func renews(knownToBeExpired: Bool) async throws {
        // 两种过期:自己算得出过期了(不带令牌去问),或 server 提前作废
        let rig = try await rig { $0.lifetime = knownToBeExpired ? 1 : 3600 }
        try await rig.mounting.logIn("lab").get()
        rig.world.quirks.lifetime = 3600
        rig.world.expireAccess()
        let before = try rig.keychain.data(forAccount: try #require(rig.keychain.accounts.first))

        let tools = await rig.agentTools()
        #expect(try await rig.echo(tools).ok)
        #expect(rig.world.renewals == 1 && rig.browser.opened.count == 1)
        #expect(try rig.keychain.data(forAccount: rig.keychain.accounts[0]) != before && rig.keychain.accounts.count == 1)
        let forms = rig.world.service.requests("POST", "/token").map(\.form)
        #expect(forms.count == 2 && forms[0]["client_id"] == forms[1]["client_id"] && forms[0]["client_id"]?.hasPrefix("fake-client-") == true)
        #expect(rig.world.service.requests("POST", "/register").count == 1)
        #expect(rig.notices.all.isEmpty)
        await rig.close()
    }

    @Test("几个调用同时撞上过期,其中一个的 401 等别的都续完了才回来:一共只续一次,都调成,登录还在")
    func renewsOnceForMany() async throws {
        let rig = try await rig(), gate = DispatchSemaphore(value: 0), turn = Turn()
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        rig.world.expireAccess()
        // 头一个到的带的一定是旧令牌
        rig.world.quirks.before = { if $0.json["method"] as? String == "tools/call", turn.isFirst() { _ = gate.wait(timeout: .now() + 300) } }
        async let replies = withThrowingTaskGroup(of: ToolResult.self) { group in
            for _ in 0..<6 { group.addTask { try await rig.echo(tools) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(await TestWaits.until { rig.world.calls == 5 })
        gate.signal()
        let results = try await replies
        #expect(results.count == 6 && results.allSatisfy(\.ok))
        #expect(await rig.state() == .loggedIn)
        #expect(rig.world.calls == 6 && rig.world.renewals == 1)
        await rig.close()
    }

    /// 给并发到来的排个先后:头一个拿到 true
    private final class Turn: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        func isFirst() -> Bool {
            lock.withLock {
                defer { taken = true }
                return !taken
            }
        }
    }

    @Test("开工时正在续期,任务被停止:停得下来,断开的连接不再重发;登录不丢,下一件任务照常用,不用重新登录", arguments: [
        "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server", "/token",
    ])
    func stopsWhileRenewing(at step: String) async throws {
        let rig = try await rig(), gate = DispatchSemaphore(value: 0), turn = Turn()
        try await rig.mounting.logIn("lab").get()
        rig.world.expireAccess()
        rig.world.quirks.before = { if $0.path == step, turn.isFirst() { _ = gate.wait(timeout: .now() + 300) } }
        let before = rig.world.server.requests(step).count + rig.world.service.requests(step).count
        let server = try #require(rig.mounting.loadConfig().server(named: "lab")), connector = await rig.mounting.client.remote
        let start = Task { try await connector.connect(server, timeout: .seconds(600), onClosed: {}) }
        #expect(await TestWaits.until { rig.world.server.requests(step).count + rig.world.service.requests(step).count > before })
        start.cancel()
        // 等连接拆完再放行:续期回来时,那条连接的会话已经作废了
        let ended = await TestWaits.value(Task { await start.result })
        // 停止不管用的话,续期自己的时限(约 15 秒)一到也会收场,但那是续期失败,不是取消
        #expect(throws: CancellationError.self) { _ = try ended?.get() }
        let handshakes = { rig.world.server.requests("/mcp").count { $0.json["method"] as? String == "initialize" } }
        let seen = handshakes(), stale = try rig.keychain.data(forAccount: account + rig.world.server.origin)
        gate.signal()
        #expect(await TestWaits.until { (try? rig.keychain.data(forAccount: account + rig.world.server.origin)) != stale })

        #expect(try await rig.echo(await rig.agentTools()).ok)
        #expect(handshakes() == seen + 1)
        #expect(await rig.state() == .loggedIn)
        #expect(rig.world.renewals == 1 && rig.browser.opened.count == 1 && rig.notices.all.isEmpty)
        await rig.close()
    }

    @Test("授权服务批的权限比 server 列的少:续期不多要,过期了照样续得上")
    func renewsNarrowGrant() async throws {
        let rig = try await rig { $0.grantsLess = true }
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        rig.world.expireAccess()
        #expect(try await rig.echo(tools).ok)
        #expect(await rig.state() == .loggedIn)
        #expect(rig.world.renewals == 1 && rig.notices.all.isEmpty)
        await rig.close()
    }

    @Test("授权服务续期时没给新的续期令牌:旧的接着用,下一次还续得上")
    func keepsRefreshToken() async throws {
        let rig = try await rig { $0.renewal = .keepsRefreshToken }
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        for _ in 0..<2 {
            rig.world.expireAccess()
            #expect(try await rig.echo(tools).ok)
        }
        #expect(rig.world.renewals == 2)
        await rig.close()
    }

    @Test("续不上:回到未登录,钥匙串里不留,提示用户一次,agent 每次都得到可读的失败,不开浏览器")
    func lapses() async throws {
        let rig = try await rig()
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        rig.world.quirks.renewal = .rejected
        rig.world.expireAccess()

        for _ in 0..<2 {
            let refused = try await rig.echo(tools)
            #expect(!refused.ok && refused.effect == nil && refused.detail.contains("要用户来做"))
        }
        _ = await rig.agentTools() // 又一件任务开工,不再提示
        #expect(rig.notices.all == ["MCP server「lab」登录失效了、续不上,要在设置的「Agent 配置」里重新点它那一行的「登录」"])
        #expect(await rig.state() == .loggedOut)
        #expect(rig.keychain.accounts.isEmpty && rig.browser.opened.count == 1 && rig.world.calls == 0)

        // 重新登录过又失效的,是新的一回,再提示一次
        rig.world.quirks.renewal = .rotates
        try await rig.mounting.logIn("lab").get()
        #expect(try await rig.echo(tools).ok)
        rig.world.quirks.renewal = .rejected
        rig.world.expireAccess()
        #expect(try await !rig.echo(tools).ok)
        #expect(rig.notices.all.count == 2)
        await rig.close()
    }

    @Test("授权服务一时坏了或限流:这次失败说清楚,登录还在;它好了不用重新登录", arguments: [503, 429])
    func survivesOutage(status: Int) async throws {
        let rig = try await rig()
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        rig.world.quirks.renewal = .down(status: status)
        rig.world.expireAccess()
        let failed = try await rig.echo(tools)
        #expect(!failed.ok && failed.effect == nil && failed.detail.contains("没续成(") && failed.detail.contains("HTTP \(status)"))
        #expect(await rig.state() == .loggedIn)
        #expect(rig.keychain.accounts.count == 1 && rig.notices.all.isEmpty)

        rig.world.quirks.renewal = .rotates
        #expect(try await rig.echo(tools).ok)
        #expect(rig.browser.opened.count == 1)
        await rig.close()
    }

    // MARK: 没走完的登录

    enum Mishap: String, CaseIterable { case wrongState, denied, timedOut, cancelled, noBrowser, noRegistration, noService }

    @Test("state 不对、用户拒绝、超时、取消、打不开浏览器、不让注册、没有授权服务:各有说法,监听关掉,什么都没存", arguments: Mishap.allCases)
    func mishaps(_ mishap: Mishap) async throws {
        let habit: FakeBrowser.Habit = switch mishap {
        case .timedOut, .cancelled: .idle
        case .noBrowser: .missing
        default: .follows
        }
        let rig = try await rig(FakeBrowser(habit), loginTimeout: mishap == .timedOut ? Self.shortLimit : .seconds(30)) {
            $0.wrongState = mishap == .wrongState
            $0.denies = mishap == .denied
            $0.registers = mishap != .noRegistration
            $0.hasService = mishap != .noService
        }
        let login = Task { await rig.mounting.logIn("lab") }
        if mishap == .cancelled {
            #expect(await TestWaits.until { rig.browser.callbackPort.map(FakeBrowser.isListening) == true })
            login.cancel()
        }
        let expected: MCPLoginError = switch mishap {
        case .wrongState: .stateMismatch
        case .denied: .denied
        case .timedOut: .timedOut
        case .cancelled: .cancelled
        case .noBrowser: .browserNotOpened
        case .noRegistration: .registrationUnsupported
        case .noService: .noLoginService
        }
        let outcome = try #require(await TestWaits.value(login))
        guard case .failure(let error) = outcome else { Issue.record("没走完却说成了"); return }
        #expect(error == expected)
        #expect(!error.localizedDescription.isEmpty && !error.localizedDescription.contains("MCPLoginError"))
        #expect(rig.keychain.accounts.isEmpty)
        #expect(rig.world.service.requests("POST", "/token").isEmpty)
        #expect(await rig.state() == .loggedOut)
        if [.noRegistration, .noService].contains(mishap) {
            #expect(rig.browser.opened.isEmpty)
        } else {
            let port = try #require(rig.browser.callbackPort)
            #expect(await TestWaits.until { !FakeBrowser.isListening(port) })
        }
        await rig.close()
    }

    @Test("授权页打开之前取消,或到了时限:不再往下走,之后浏览器也不会冒出来;再点一次能走完", arguments: [
        "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server", "/register",
    ], [MCPLoginError.cancelled, .timedOut])
    func stopsBeforeBrowser(at step: String, ending: MCPLoginError) async throws {
        let rig = try await rig(loginTimeout: ending == .timedOut ? Self.shortLimit : .seconds(30)), gate = DispatchSemaphore(value: 0), turn = Turn()
        rig.world.quirks.before = { if $0.path == step, turn.isFirst() { _ = gate.wait(timeout: .now() + 300) } }
        let login = Task { await rig.mounting.logIn("lab") }
        #expect(await TestWaits.until { rig.world.server.requests(step).count + rig.world.service.requests(step).count == 1 })
        if ending == .cancelled { login.cancel() }
        guard case .failure(let error)? = await TestWaits.value(login) else { Issue.record("没有停下来"); return }
        #expect(error == ending)
        let registered = rig.world.service.requests("/register").count
        gate.signal()

        // 没停住的话,它比从头再来的这一次先走到打开浏览器
        try await rig.mounting.logIn("lab").get()
        #expect(rig.browser.opened.count == 1)
        #expect(rig.world.service.requests("/register").count == registered + 1)
        await rig.close()
    }

    // MARK: 退出、换地址、自己写了请求头的

    @Test("退出登录:钥匙串里那一条没了;跑着的 agent 再调,得到要登录的说明,不开浏览器")
    func logsOut() async throws {
        let rig = try await rig()
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        #expect(try await rig.echo(tools).ok)
        #expect(rig.keychain.accounts == [account + rig.world.server.origin])

        try await rig.mounting.logOut("lab").get()
        #expect(rig.keychain.accounts.isEmpty)
        #expect(await rig.state() == .loggedOut)
        let refused = try await rig.echo(tools)
        #expect(!refused.ok && refused.detail.contains("还没登录"))
        #expect(rig.world.calls == 1 && rig.browser.opened.count == 1)
        // 重新开工后目录里没有它的工具,记得名字去调的,说法一样
        #expect(try await rig.echo(await rig.agentTools()).detail.contains("还没登录"))
        await rig.close()
    }

    @Test("续期续到一半退出登录:换来的新令牌不写回钥匙串,那次调用得到要登录的说明")
    func logsOutDuringRenewal() async throws {
        let rig = try await rig(), gate = DispatchSemaphore(value: 0)
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        rig.world.quirks.before = { if $0.path == "/token" { _ = gate.wait(timeout: .now() + 300) } }
        rig.world.expireAccess()
        let call = Task { try await rig.echo(tools) }
        #expect(await TestWaits.until { rig.world.renewals == 1 })
        try await rig.mounting.logOut("lab").get()
        gate.signal()
        let refused = try await call.value
        #expect(!refused.ok && refused.detail.contains("还没登录"))
        #expect(rig.keychain.accounts.isEmpty)
        #expect(await rig.state() == .loggedOut)
        await rig.close()
    }

    @Test("地址换了主机:旧令牌取不到,新主机一个令牌也收不到;在设置里保存之后,旧主机那条也删掉")
    func boundToHost() async throws {
        let rig = try await rig(), other = try await LoginWorld.start()
        try await rig.mounting.logIn("lab").get()
        let old = try #require(rig.world.issued.first { $0.hasPrefix("fake-access") })
        try rig.moveServer(to: other.url)

        #expect(await rig.agentTools().specs.isEmpty)
        #expect(await rig.state() == .loggedOut)
        #expect(!other.server.requests.isEmpty && other.server.requests.allSatisfy { !$0.text.contains(old) && $0.bearer == nil })
        #expect(other.service.requests("POST", "/token").isEmpty)

        try rig.moveServer(to: rig.world.url)
        _ = rig.mounting.load()
        #expect(await rig.state() == .loggedIn)
        let url = try #require(URL(string: other.url))
        _ = try await rig.mounting.save(MCPConfig(servers: [MCPServerConfig(name: "lab", transport: .http(url: url, headers: [:]))])).get()
        #expect(rig.keychain.accounts.isEmpty)
        other.stop()
        await rig.close()
    }

    @Test("登录那几分钟里 mcp.json 换了地址:不采用,钥匙串里不留")
    func movedDuringLogin() async throws {
        let rig = try await rig(FakeBrowser(.idle)), browser = FakeBrowser()
        let login = Task { await rig.mounting.logIn("lab") }
        try #require(await TestWaits.until { rig.browser.opened.count == 1 })
        try rig.moveServer(to: "https://elsewhere.example.com/mcp")
        _ = await browser.open(rig.browser.opened[0])
        guard case .failure? = await TestWaits.value(login) else { Issue.record("地址换了还说成了"); return }
        #expect(rig.keychain.accounts.isEmpty)
        await rig.close()
    }

    @Test("配置里自己写了 Authorization 头的:照旧用它,401 也不去找授权服务,设置里没有登录")
    func ownHeaderWins() async throws {
        let rig = try await rig(headers: ["authorization": "Bearer fake-own-0001"])
        #expect(await rig.agentTools().specs.isEmpty)
        #expect(rig.world.server.requests.map(\.path) == ["/mcp"] && rig.world.server.requests[0].bearer == "fake-own-0001")
        #expect(rig.world.service.requests.isEmpty)
        #expect(await rig.state() == .notNeeded)
        #expect(rig.notices.all.first?.contains("Authentication required") == true)
        await rig.close()
    }

    // MARK: 令牌不外露

    @Test("令牌只在钥匙串里:mcp.json、提示、给 agent 的事实、错误文字里都没有,哪怕 server 把它抄进报错;换密钥那一层盯上了它")
    func tokensStayPut() async throws {
        let rig = try await rig()
        let file = try Data(contentsOf: rig.file)
        _ = await rig.agentTools()
        try await rig.mounting.logIn("lab").get()
        var said: [String] = []
        let tools = await rig.agentTools()
        rig.world.expireAccess()
        #expect(try await rig.echo(tools).ok)
        rig.world.quirks.echoesToken = true
        let echoed = try await rig.echo(tools)
        #expect(!echoed.ok && echoed.detail.contains("没法用") && echoed.detail.contains("〔令牌〕"))
        said.append(echoed.detail)
        rig.world.quirks.renewal = .down(status: 503)
        rig.world.expireAccess()
        said.append(try await rig.echo(tools).detail)
        rig.world.quirks.renewal = .rejected
        said.append(try await rig.echo(tools).detail)
        try await rig.mounting.logIn("lab").get()

        let issued = rig.world.issued
        #expect(issued.count == 8) // 两次登录各一个授权码、一对令牌,续期一对
        let stored = try #require(try rig.keychain.data(forAccount: account + rig.world.server.origin))
        #expect(issued.count { String(decoding: stored, as: UTF8.self).contains($0) } == 2)
        #expect(try Data(contentsOf: rig.file) == file)
        said += rig.notices.all + rig.facts.all + rig.browser.opened.map(\.absoluteString) + rig.browser.pages
        said.append("\(String(describing: try JSONDecoder().decode(MCPLoginRecord.self, from: stored)))")
        for token in issued { #expect(said.allSatisfy { !$0.contains(token) }) }
        let tokens = Set(issued.filter { !$0.hasPrefix("fake-code") })
        #expect(tokens.isSubset(of: rig.watched.all))
        await rig.close()
    }

    @Test("换令牌、续期的地址回重定向,或 server 改口说换了授权服务:续期令牌都不去别的来源", arguments: [true, false])
    func renewalStaysHome(redirected: Bool) async throws {
        let rig = try await rig(), other = try await LoginWorld.start()
        try await rig.mounting.logIn("lab").get()
        let tools = await rig.agentTools()
        if redirected {
            rig.world.quirks.renewal = .redirected(other.service.origin + "/token")
        } else {
            rig.world.quirks.advertisedService = other.service.origin
        }
        rig.world.expireAccess()
        let reply = try await rig.echo(tools)
        #expect(reply.ok != redirected)
        #expect(rig.world.renewals >= 1)
        #expect(other.service.requests("POST", "/token").isEmpty)
        for token in rig.world.issued { #expect(other.service.requests.allSatisfy { !$0.text.contains(token) }) }
        #expect(await rig.state() == .loggedIn)
        other.stop()
        await rig.close()
    }
}
