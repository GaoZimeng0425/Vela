import Foundation
import Plugins
import Testing
import TestTempRoot
@testable import Vela

/// 设置页认的 `PluginInfo` 由 `PluginOverview.info` 给:状态文案拿它产出的来测,手写的假数据对不上真实现
@MainActor
@Suite("插件页:照真实现给的数据")
struct PluginOverviewStatusTests {
    private let required = #""userConfig":{"token":{"type":"string","title":"t","description":"d","required":true,"sensitive":true}},"#
    private let service = #""services":{"s":{"command":"run","actions":[{"name":"reply","description":"d","inputSchema":{"type":"object"}}]}}"#
    private var needsToken: String { #"{"name":"p",\#(required)\#(service)}"# }
    private var plain: String { #"{"name":"p",\#(service)}"# }

    /// 临时目录里的一个本机插件,照真的读法读出来。`approved`:认可的是现在这一份
    private func info(_ manifest: String, state: String, approved: Bool = false,
                      live: PluginOverview.Live = .init()) async throws -> PluginInfo {
        let base = TestTempRoot.url.appendingPathComponent("plugin-overview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let code = base.appendingPathComponent("code/p")
        let root = base.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: code.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("p"), withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: code.appendingPathComponent(".claude-plugin/plugin.json"))
        let file = root.appendingPathComponent("p/state.json")
        let record = #"{"version":1,"source":{"kind":"folder","path":"\#(code.path)"},\#(state)}"#
        try Data(record.utf8).write(to: file)
        if approved {
            let fingerprint = try #require(await PluginStore(root: root).installed().first?.manifest?.fingerprint)
            try Data(record.dropLast().appending(#","approved":"\#(fingerprint)"}"#).utf8).write(to: file)
        }
        let plugin = try #require(await PluginStore(root: root).installed().first)
        return PluginOverview.info(plugin, live)
    }

    private func text(_ plugin: PluginInfo) -> String { PluginStatusText.of(plugin, now: Date()).text }

    @Test("关着又缺参数的说缺几个,不说已关闭;拨开关先弹窗")
    func offAndMissing() async throws {
        let empty = try await info(needsToken, state: #""enabled":false"#, approved: true)
        #expect(text(empty) == "还差 1 个参数")
        #expect(empty.needsDialogToEnable)
        // 存过钥匙串、现在里面没有了
        let lost = try await info(needsToken, state: #""enabled":false,"values":{"token":"${keychain}"}"#, approved: true)
        #expect(text(lost) == "还差 1 个参数")
        #expect(lost.needsDialogToEnable)
    }

    @Test("开着缺参数的也一样")
    func onAndMissing() async throws {
        #expect(try await text(info(needsToken, state: #""enabled":true"#, approved: true)) == "还差 1 个参数")
    }

    @Test("没打开过、关着、命令变了")
    func review() async throws {
        #expect(try await text(info(plain, state: #""enabled":false"#)) == "没打开过")
        let off = try await info(plain, state: #""enabled":false"#, approved: true)
        #expect(text(off) == "已关闭")
        #expect(!off.needsDialogToEnable)
        #expect(try await text(info(plain, state: #""enabled":false,"approved":"old""#)) == "要跑的命令变了,打开看一眼")
    }

    @Test("开着的照接线给的状态说")
    func running() async throws {
        let live = PluginOverview.Live(state: .launched(at: .distantPast, lostAt: nil))
        #expect(try await text(info(plain, state: #""enabled":true"#, approved: true, live: live)) == "已启动,还没接入")
    }

    @Test("开着又出了问题的关得掉,关着的不让开")
    func brokenCanStillBeTurnedOff() async throws {
        let on = try await info("{", state: #""enabled":true"#)
        #expect(on.problem != nil)
        #expect(!PluginRow.locksToggle(on, isOn: true, isSwitching: false))
        let off = try await info("{", state: #""enabled":false"#)
        #expect(PluginRow.locksToggle(off, isOn: false, isSwitching: false))
    }

    @Test("所在仓库正在移除时开关锁住")
    func removingLocksToggle() async throws {
        let plugin = try await info(plain, state: #""enabled":true"#, approved: true)
        #expect(!PluginRow.locksToggle(plugin, isOn: true, isSwitching: false))
        #expect(PluginRow.locksToggle(plugin, isOn: true, isSwitching: false, isRemoving: true))
    }

    @Test("整个仓库用不了时的那句话")
    func setAsideTitle() {
        #expect(PluginRepositorySection.setAsideTitle(1, of: 1) == "这个插件 Vela 用不了")
        #expect(PluginRepositorySection.setAsideTitle(3, of: 3) == "3 个插件 Vela 都用不了")
        #expect(PluginRepositorySection.setAsideTitle(1, of: 3) == "另有 1 个 Vela 用不了")
    }

    @Test("只有接下来会变的那几种挂定时器")
    func pace() async throws {
        let now = Date()
        let pace = { (state: PluginState) async throws -> PluginStatusText.Pace in
            let live = PluginOverview.Live(state: state)
            let plugin = try await info(plain, state: #""enabled":true"#, approved: true, live: live)
            return PluginStatusText.pace(of: plugin, now: now)
        }
        #expect(try await pace(.launched(at: now, lostAt: nil)) == .once(now.addingTimeInterval(10.1)))
        #expect(try await pace(.launched(at: .distantPast, lostAt: nil)) == .still)
        #expect(try await pace(.launched(at: now, lostAt: now)) == .still)
        #expect(try await pace(.failed(PluginFailure(reason: "x", retryAt: now, attempt: 1))) == .everySecond)
        #expect(try await pace(.failed(PluginFailure(reason: "x", retryAt: nil, attempt: 5))) == .still)
        #expect(try await pace(.connected(services: 1)) == .still)
    }

    @Test("存过钥匙串、现在没了的选填项:拨开关也先弹窗")
    func lostOptionalSecret() async throws {
        let manifest = #"{"name":"p","userConfig":{"token":{"type":"string","title":"t","description":"d","sensitive":true}},\#(service)}"#
        let lost = try await info(manifest, state: #""enabled":false,"values":{"token":"${keychain}"}"#, approved: true)
        #expect(lost.needsDialogToEnable)
    }

    @Test("只带 MCP 的关着时收起来")
    func toolsOnly() async throws {
        let plugin = try await info(#"{"name":"p","mcpServers":{"a":{"command":"x"}}}"#, state: #""enabled":false"#)
        #expect(plugin.isSetAside)
        #expect(text(plugin) == PluginManifestError.nothingUsable(["mcpServers"]).message)
    }
}
