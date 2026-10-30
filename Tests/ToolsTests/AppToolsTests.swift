import Foundation
import Testing
import AgentCore
@testable import Tools

/// list_apps / quit_app:应用目录经协议注入,这里用假目录测工具层的匹配、输出与边界。
@Suite("AppTools")
struct AppToolsTests {
    final class FakeCatalog: AppCataloging, @unchecked Sendable {
        private let lock = NSLock()
        var installed: [String] = []
        var running: [RunningApp] = []
        /// quit 的结果:true = 已退出;false = 请求已发但还没退(等用户确认保存)
        var quitResult = true
        private var quitCalls: [String] = []

        func installedApps() async -> [String] { installed }
        func runningApps() async -> [RunningApp] { running }
        func quit(_ app: RunningApp) async -> Bool {
            lock.withLock { quitCalls.append(app.name) }
            return quitResult
        }
        var quitted: [String] { lock.withLock { quitCalls } }
    }

    private static func app(_ name: String, aliases: Set<String> = [], active: Bool = false) -> RunningApp {
        RunningApp(pid: 1, name: name, aliases: aliases.union([name.lowercased()]), isActive: active)
    }

    private func list(_ catalog: FakeCatalog, _ args: [String: String]) async -> ToolResult {
        await ListAppsTool(catalog: catalog).execute(ToolCall(name: "list_apps", args: args))
    }

    private func quit(_ catalog: FakeCatalog, _ name: String) async -> ToolResult {
        await QuitAppTool(catalog: catalog).execute(ToolCall(name: "quit_app", args: ["name": name]))
    }

    // MARK: - list_apps

    @Test("运行中:列出应用名并标出前台;默认就是运行中")
    func listRunning() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("微信"), Self.app("备忘录", active: true)]
        let result = await list(catalog, [:])
        #expect(result.ok)
        #expect(result.detail == "运行中的应用(2):微信、备忘录(前台)")
    }

    @Test("已安装:保持目录给的顺序(目录已排序),标出正在运行的(按别名认,中文名英文名都算)")
    func listInstalledMarksRunning() async {
        let catalog = FakeCatalog()
        catalog.installed = ["Safari", "WeChat", "备忘录"]
        catalog.running = [Self.app("微信", aliases: ["wechat"])]
        let result = await list(catalog, ["kind": "installed"])
        #expect(result.ok)
        #expect(result.detail == "已安装的应用(3):Safari、WeChat(运行中)、备忘录")
    }

    @Test("关键词过滤:不分大小写,只返回匹配项;没有匹配如实说")
    func listFiltered() async {
        let catalog = FakeCatalog()
        catalog.installed = ["Safari", "Safari Technology Preview", "备忘录"]
        let hit = await list(catalog, ["kind": "installed", "query": "safari"])
        #expect(hit.detail == "已安装且名字含「safari」的应用(2):Safari、Safari Technology Preview")
        let miss = await list(catalog, ["kind": "installed", "query": "飞书"])
        #expect(miss.ok && miss.detail == "已安装的应用里没有名字含「飞书」的")
    }

    @Test("太多时截断并提示用关键词缩小")
    func listTruncated() async {
        let catalog = FakeCatalog()
        catalog.installed = (1...250).map { String(format: "App%03d", $0) }
        let result = await list(catalog, ["kind": "installed"])
        #expect(result.detail.hasPrefix("已安装的应用(250,只列前 200 个,可用 query 缩小):App001、"))
        #expect(!result.detail.contains("App201"))
    }

    @Test("kind 不认识:可读失败")
    func listBadKind() async {
        #expect(!(await list(FakeCatalog(), ["kind": "all"])).ok)
    }

    // MARK: - quit_app

    @Test("退出:按别名找到运行中的应用并请求退出")
    func quitByAlias() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("微信", aliases: ["wechat"]), Self.app("备忘录")]
        let result = await quit(catalog, "WeChat")
        #expect(result.ok && result.detail == "已退出 微信")
        #expect(catalog.quitted == ["微信"])
    }

    @Test("请求已发但没退:如实说应用可能在等确认保存(不强制)")
    func quitPending() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("文本编辑")]
        catalog.quitResult = false
        let result = await quit(catalog, "文本编辑")
        #expect(result.ok)
        #expect(result.detail.contains("还没退出") && result.detail.contains("保存"))
    }

    @Test("没在运行 / 名字含糊 / 缺名字:失败且不发退出")
    func quitFailures() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("Safari"), Self.app("Safari Technology Preview")]
        let missing = await quit(catalog, "备忘录")
        #expect(!missing.ok && missing.detail.contains("没有在运行"))
        let ambiguous = await quit(catalog, "saf")
        #expect(!ambiguous.ok && ambiguous.detail.contains("Safari、Safari Technology Preview"))
        let empty = await QuitAppTool(catalog: catalog).execute(ToolCall(name: "quit_app", args: [:]))
        #expect(!empty.ok)
        #expect(catalog.quitted.isEmpty)
    }

    @Test("名字完全一致优先于包含:Safari 不和 Safari Technology Preview 混")
    func quitExactBeatsContains() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("Safari"), Self.app("Safari Technology Preview")]
        #expect((await quit(catalog, "safari")).ok)
        #expect(catalog.quitted == ["Safari"])
    }

    @Test("注册表:两个新工具都在全家桶里")
    func registered() {
        let names = ToolRegistry(apps: FakeCatalog()).names
        #expect(names.contains("list_apps") && names.contains("quit_app"))
    }

    @Test("真系统冒烟(只读):已安装里能找到 Safari(中文系统显示名是「Safari浏览器」)、运行中有访达,别名含英文名")
    func systemCatalogSmoke() async {
        let catalog = SystemAppCatalog()
        let installed = await catalog.installedApps()
        #expect(installed.contains { $0.lowercased().contains("safari") })
        let running = await catalog.runningApps()
        #expect(running.contains { $0.aliases.contains("finder") })
    }
}
