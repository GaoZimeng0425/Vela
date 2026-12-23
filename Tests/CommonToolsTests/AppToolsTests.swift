import AgentCore
import Foundation
import Testing
@testable import CommonTools

/// list_apps / quit_app:应用目录经协议注入,这里用假目录测工具层的匹配、输出与边界。
@Suite("AppTools", .timeLimit(.minutes(1)))
struct AppToolsTests {
    final class FakeCatalog: AppCataloging, @unchecked Sendable {
        private let lock = NSLock()
        var installed: [InstalledApp] = []
        var running: [RunningApp] = []
        var quitResult = QuitOutcome.quit
        private var quitCalls: [String] = []

        func installedApps() async -> [InstalledApp] { installed }
        func runningApps() async -> [RunningApp] { running }
        func quit(_ app: RunningApp) async -> QuitOutcome {
            lock.withLock { quitCalls.append(app.name) }
            return quitResult
        }

        var quitted: [String] { lock.withLock { quitCalls } }
    }

    private static func app(_ name: String, aliases: Set<String> = [], active: Bool = false) -> RunningApp {
        RunningApp(pid: 1, name: name, aliases: aliases.union([name.lowercased()]), isActive: active)
    }

    private static func installed(_ name: String, aliases: Set<String> = []) -> InstalledApp {
        InstalledApp(name: name, aliases: aliases.union([name.lowercased()]))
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
        catalog.installed = [Self.installed("Safari"), Self.installed("WeChat"), Self.installed("备忘录")]
        catalog.running = [Self.app("微信", aliases: ["wechat"])]
        let result = await list(catalog, ["kind": "installed"])
        #expect(result.ok)
        #expect(result.detail == "已安装的应用(3):Safari、WeChat(运行中)、备忘录")
    }

    @Test("关键词过滤:不分大小写,只返回匹配项;没有匹配如实说")
    func listFiltered() async {
        let catalog = FakeCatalog()
        catalog.installed = [Self.installed("Safari"), Self.installed("Safari Technology Preview"), Self.installed("备忘录")]
        let hit = await list(catalog, ["kind": "installed", "query": "safari"])
        #expect(hit.detail == "已安装且名字含「safari」的应用(2):Safari、Safari Technology Preview")
        let miss = await list(catalog, ["kind": "installed", "query": "飞书"])
        #expect(miss.ok && miss.detail == "已安装的应用里没有名字含「飞书」的")
    }

    @Test("太多时截断并提示用关键词缩小")
    func listTruncated() async {
        let catalog = FakeCatalog()
        catalog.installed = (1...250).map { Self.installed(String(format: "App%03d", $0)) }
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
        catalog.quitResult = .pending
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

    @Test("已安装:英文名也能搜到中文显示名的应用(按别名过滤,输出仍是显示名)")
    func listInstalledByAlias() async {
        let catalog = FakeCatalog()
        catalog.installed = [Self.installed("微信", aliases: ["wechat"]), Self.installed("备忘录", aliases: ["notes"])]
        let result = await list(catalog, ["kind": "installed", "query": "wechat"])
        #expect(result.detail == "已安装且名字含「wechat」的应用(1):微信")
    }

    @Test("半截名字即使只对上一个也不退出:只给提示,放行面板上的名字必须就是被退出的应用")
    func quitPartialNameNeverActs() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("Xcode")]
        let result = await quit(catalog, "code")
        #expect(!result.ok && result.detail.contains("Xcode") && result.detail.contains("完整名字"))
        #expect(catalog.quitted.isEmpty)
    }

    @Test("同名多实例:分不清关哪个,如实说,不让模型反复重试")
    func quitSameNameInstances() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("Safari"), Self.app("Safari")]
        let result = await quit(catalog, "Safari")
        #expect(!result.ok && result.detail.contains("2 个同名实例"))
        #expect(catalog.quitted.isEmpty)
    }

    @Test("退出请求没被接受:失败,不说成在等保存")
    func quitNotSent() async {
        let catalog = FakeCatalog()
        catalog.running = [Self.app("备忘录")]
        catalog.quitResult = .notSent
        let result = await quit(catalog, "备忘录")
        #expect(!result.ok && result.detail.contains("没接受退出请求"))
    }

    @Test("注册表:两个新工具都在全家桶里")
    func registered() {
        let names = ToolRegistry(apps: FakeCatalog()).names
        #expect(names.contains("list_apps") && names.contains("quit_app"))
    }

    @Test("真系统冒烟(只读):已安装里能按英文名找到 Safari(带 hidden 标记的系统链接)与访达(CoreServices)")
    func systemCatalogSmoke() async {
        // 只测已安装:运行中依赖图形登录会话,SSH / CI 下没有访达
        let installed = await SystemAppCatalog().installedApps()
        #expect(installed.contains { $0.aliases.contains("safari") })
        #expect(installed.contains { $0.aliases.contains("finder") })
    }
}
