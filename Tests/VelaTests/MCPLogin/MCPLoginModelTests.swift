import Foundation
import MCPServer
import Testing
import TestWaits
@testable import Vela

/// 设置里 MCP 那一行的登录(ADR-0018):状态、登录、取消、退出
@Suite("MCP 登录的设置", .timeLimit(.minutes(1)))
@MainActor
struct MCPLoginModelTests {
    @Test("登录到退出:行上的状态跟着变;进行中时别的点不动")
    func inAndOut() async throws {
        let rig = try MCPLoginRig(world: try await .start())
        let model = MCPLoginModel(source: rig.mounting)
        await model.refresh()
        #expect(model.states == ["lab": .unknown])

        model.logIn("lab")
        #expect(model.loggingIn == "lab")
        model.logIn("lab")
        #expect(await TestWaits.untilOnMain(within: .seconds(20)) { model.loggingIn == nil })
        #expect(model.states == ["lab": .loggedIn] && model.failure == nil && rig.browser.opened.count == 1)

        await model.logOut("lab")
        #expect(model.states == ["lab": .loggedOut] && rig.keychain.accounts.isEmpty)
        await rig.close()
    }

    @Test("取消:回到没登录,说一声;再点能重新来。没成的原因留在那一行,下次点就清掉")
    func cancels() async throws {
        let rig = try MCPLoginRig(world: try await .start(), browser: FakeBrowser(.idle))
        let model = MCPLoginModel(source: rig.mounting)
        model.logIn("lab")
        #expect(await TestWaits.untilOnMain { rig.browser.opened.count == 1 })
        model.cancel()
        #expect(await TestWaits.untilOnMain { model.loggingIn == nil })
        #expect(model.failure == .init(server: "lab", error: .cancelled) && model.states == ["lab": .loggedOut])

        model.logIn("lab")
        #expect(model.failure == nil && model.loggingIn == "lab")
        model.cancel()
        #expect(await TestWaits.untilOnMain { model.loggingIn == nil })
        await rig.close()
    }

    @Test("「Agent 配置」页:打开时就看得到登录状态;给这个 server 写上 Authorization 头保存,登录那一条删掉、按钮不再出")
    func followsPage() async throws {
        let rig = try MCPLoginRig(world: try await .start())
        try await rig.mounting.logIn("lab").get()
        let hooks = HookMounting(configURL: rig.directory.appendingPathComponent("hooks.json"), client: rig.mounting.client,
                                 mcpConfig: { .empty }, announce: { _ in })
        let store = AgentConfigStore(agentsDirectory: rig.directory.appendingPathComponent("agents"),
                                     skillsDirectory: rig.directory.appendingPathComponent("skills"), trash: { _ in })
        let page = AgentConfigSettingsModel(mcp: rig.mounting, hooks: hooks, store: store, reload: { "" })
        await page.refresh()
        #expect(page.logins.states == ["lab": .loggedIn])

        let url = try #require(URL(string: rig.world.url))
        let server = MCPServerConfig(name: "lab", transport: .http(url: url, headers: ["Authorization": "Bearer fake-own-0001"]))
        try await page.save(mcp: MCPConfig(servers: [server])).get()
        #expect(page.logins.states == ["lab": .notNeeded] && rig.keychain.accounts.isEmpty)
        await rig.close()
    }

    @Test("设置页开着时登录失效了:不用重开页面,那一行就变成未登录")
    func followsLapse() async throws {
        let rig = try MCPLoginRig(world: try await .start())
        let model = MCPLoginModel(source: rig.mounting)
        model.logIn("lab")
        #expect(await TestWaits.untilOnMain(within: .seconds(20)) { model.states == ["lab": .loggedIn] })
        rig.world.quirks.renewal = .rejected
        rig.world.expireAccess()
        _ = await rig.agentTools()
        #expect(await TestWaits.untilOnMain { model.states == ["lab": .loggedOut] })
        await rig.close()
    }
}
