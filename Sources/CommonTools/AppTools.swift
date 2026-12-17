import AppKit
import Foundation
import AgentCore

// MARK: - 应用目录(注入点:真实现读系统,测试注入假目录)

/// 一个正在运行的应用(只含普通前台类应用,即 Dock 里有图标的那些;菜单栏小工具不在内)。
public struct RunningApp: Sendable, Equatable {
    public let pid: pid_t
    public let bundleID: String?
    /// 显示名(系统本地化名,如「备忘录」)
    public let name: String
    /// 可匹配的名字(全小写):显示名、包文件名、Info.plist 名、中文名
    public let aliases: Set<String>
    /// 当前前台应用
    public let isActive: Bool

    public init(pid: pid_t, bundleID: String? = nil, name: String, aliases: Set<String>, isActive: Bool) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.aliases = aliases
        self.isActive = isActive
    }
}

/// 一个已安装的应用:显示名 + 可匹配的名字(全小写)。
public struct InstalledApp: Sendable, Equatable {
    public let name: String
    public let aliases: Set<String>

    public init(name: String, aliases: Set<String>) {
        self.name = name
        self.aliases = aliases
    }
}

/// 正常退出的结果。
public enum QuitOutcome: Sendable, Equatable {
    /// 已退出
    case quit
    /// 请求已发,但等待期内没退(多半在等用户确认是否保存)
    case pending
    /// 应用没接受退出请求(已在退出中 / 拒收)
    case notSent
}

public protocol AppCataloging: Sendable {
    /// 本机已安装的应用(按显示名排序去重)
    func installedApps() async -> [InstalledApp]
    /// 正在运行的普通应用(不含 Vela 自己)
    func runningApps() async -> [RunningApp]
    /// 正常退出(等同 ⌘Q,应用自己会提示保存;绝不强制)
    func quit(_ app: RunningApp) async -> QuitOutcome
}

/// 真实现:已安装 = 扫常见应用目录(含一层子文件夹);运行中 = NSWorkspace;退出 = NSRunningApplication.terminate。
public struct SystemAppCatalog: AppCataloging {
    static let roots: [URL] = [
        "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
    ].map { URL(fileURLWithPath: $0) } + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    /// 不在应用目录里、但用户会叫得出名字的系统应用
    static let extras = [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")]

    /// 退出后最多等多久确认(应用弹保存对话框时不会在这之内退)
    private let quitWait: Duration

    public init(quitWait: Duration = .seconds(3)) {
        self.quitWait = quitWait
    }

    public func installedApps() async -> [InstalledApp] {
        var seen = Set<String>()
        return (Self.roots.flatMap { Self.appBundles(in: $0, depth: 1) } + Self.extras)
            .map { url in InstalledApp(name: Self.displayName(of: url), aliases: Self.aliases(of: url, displayName: nil)) }
            .filter { seen.insert($0.name).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 目录里的 .app;普通子文件夹(如 Microsoft Office、Adobe 套件)再往下看 `depth` 层,不进 .app 内部。
    /// 不用 .skipsHiddenFiles:/Applications/Safari.app 是带 hidden 标记的系统链接,会被一起跳过。
    static func appBundles(in dir: URL, depth: Int) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        else { return [] }
        return entries.filter { !$0.lastPathComponent.hasPrefix(".") }.flatMap { url -> [URL] in
            if url.pathExtension == "app" { return [url] }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard depth > 0, values?.isDirectory == true, values?.isSymbolicLink != true else { return [] }
            return appBundles(in: url, depth: depth - 1)
        }
    }

    public func runningApps() async -> [RunningApp] {
        // 主线程只取轻量字段;别名要读 Info.plist / 本地化文件,放到主线程外算
        let snapshot = await MainActor.run {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            return NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID && !$0.isTerminated }
                .map { ($0.processIdentifier, $0.bundleIdentifier, $0.localizedName, $0.bundleURL, $0.isActive) }
        }
        return snapshot.map { pid, bundleID, localizedName, url, isActive in
            let name = localizedName ?? url.map(Self.displayName(of:)) ?? "pid \(pid)"
            return RunningApp(pid: pid, bundleID: bundleID, name: name,
                              aliases: url.map { Self.aliases(of: $0, displayName: name) } ?? [name.lowercased()],
                              isActive: isActive)
        }
    }

    public func quit(_ app: RunningApp) async -> QuitOutcome {
        let requested = await MainActor.run { Self.current(app)?.terminate() ?? false }
        guard requested else { return .notSent }
        let deadline = ContinuousClock.now + quitWait
        while ContinuousClock.now < deadline {
            if await MainActor.run(body: { Self.current(app)?.isTerminated ?? true }) { return .quit }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return .pending
    }

    /// 按 pid 找回实例并核对包名:pid 被别的应用复用时视为原应用已不在。
    @MainActor
    private static func current(_ app: RunningApp) -> NSRunningApplication? {
        guard let running = NSRunningApplication(processIdentifier: app.pid),
              app.bundleID == nil || running.bundleIdentifier == app.bundleID else { return nil }
        return running
    }

    /// 系统显示名(Finder 里看到的,含中文本地化,如 Safari →「Safari浏览器」),去掉 .app 后缀。
    static func displayName(of url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// 全部可匹配的名字(全小写):显示名、包文件名、Info.plist 名、中文名。
    static func aliases(of url: URL, displayName: String?) -> Set<String> {
        var aliases = OpenAppTool.nameAliases(of: url)
        aliases.insert(Self.displayName(of: url).lowercased())
        if let displayName { aliases.insert(displayName.lowercased()) }
        return aliases
    }
}

// MARK: - list_apps

/// list_apps:列出正在运行的应用,或本机已安装的应用(可按关键词过滤)。只读,不需放行。
public struct ListAppsTool: AgentTool {
    public let name = "list_apps"
    public let description = "列出应用名:kind=running(默认)= 正在运行的应用(标出前台;只含 Dock 里有图标的,不含菜单栏小工具);kind=installed = 本机已安装的应用(标出正在运行的)。装得多时用 query 按名字过滤(中英文名都认)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "kind", description: "running(默认)或 installed", required: false),
        ToolParam(type: "string", name: "query", description: "名字关键词(不分大小写,可省)", required: false),
    ]
    /// 一次最多列多少个名字(超出提示用 query 缩小)
    static let limit = 200
    /// 不改屏幕,不必先看最新观察;可以和同批其他只读调用同时跑(ADR-0026 第 7 节)
    public let needsFreshObservation = false
    public let runsConcurrently = true

    private let catalog: any AppCataloging
    /// 状态块回执(状态块 v1):列过的应用名进 <vela:ctx>,这场不必再列
    private let context: ContextState?

    public init(catalog: any AppCataloging = SystemAppCatalog(), context: ContextState? = nil) {
        self.catalog = catalog
        self.context = context
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        let kind = nonEmpty(call.string("kind"))?.lowercased() ?? "running"
        let query = nonEmpty(call.string("query"))
        let needle = query?.lowercased()
        let running = await catalog.runningApps()
        await context?.note(apps: running.map(\.name))  // 回执:运行中的应用(慢变事实)
        switch kind {
        case "running":
            let apps = running.filter { app in needle.map { n in app.aliases.contains { $0.contains(n) } } ?? true }
            return .success(Self.render(
                apps.map { $0.isActive ? "\($0.name)(前台)" : $0.name },
                title: "运行中的应用", query: query, emptyScope: "运行中的应用"))
        case "installed":
            let runningNames = Set(running.flatMap(\.aliases))
            let apps = await catalog.installedApps().filter { app in needle.map { n in app.aliases.contains { $0.contains(n) } } ?? true }
            return .success(Self.render(
                apps.map { $0.aliases.isDisjoint(with: runningNames) ? $0.name : "\($0.name)(运行中)" },
                title: "已安装的应用", query: query, emptyScope: "已安装的应用"))
        default:
            return .failure("kind 只能 running 或 installed")
        }
    }

    static func render(_ names: [String], title: String, query: String?, emptyScope: String) -> String {
        if names.isEmpty {
            return query.map { "\(emptyScope)里没有名字含「\($0)」的" } ?? "\(emptyScope):无"
        }
        let head = query.map { "\(title.replacingOccurrences(of: "的应用", with: ""))且名字含「\($0)」的应用" } ?? title
        let shown = names.prefix(limit).joined(separator: "、")
        let count = names.count > limit ? "\(names.count),只列前 \(limit) 个,可用 query 缩小" : "\(names.count)"
        return "\(head)(\(count)):\(shown)"
    }
}

// MARK: - quit_app

/// quit_app:正常退出一个正在运行的应用(等同 ⌘Q;应用若有未保存内容会自己提示)。
/// 要用户放行:门控规则 quit-app:<名字>,同一应用一条延续链只问一次(AgentCore 规则表)。
/// 只认完整名字(任一别名完全一致):放行面板上的名字必须就是被退出的那个应用,半截名字不猜。
public struct QuitAppTool: AgentTool {
    public let name = "quit_app"
    public let description = "退出一个正在运行的应用(正常退出,有未保存内容时应用会自己提示保存;不强制退出)。关应用用这个,不要切到前台再按 cmd+q。名字要完整(用 list_apps 列出的名字)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "完整应用名,如 微信/Safari/备忘录"),
    ]

    private let catalog: any AppCataloging

    public init(catalog: any AppCataloging = SystemAppCatalog()) {
        self.catalog = catalog
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let name = nonEmpty(call.string("name")) else { return .failure("quit_app 缺少应用名") }
        let running = await catalog.runningApps()
        let app: RunningApp
        switch Self.match(name, in: running) {
        case .one(let found):
            app = found
        case .none(let similar) where !similar.isEmpty:
            // 目标解析失败 = 未投递 → rejected(票 A-2)
            return ToolResult(effect: .rejected, detail: "没有名字正好是「\(name)」的运行中应用;名字里含它的有:\(similar.map(\.name).joined(separator: "、")),请用完整名字")
        case .none:
            return ToolResult(effect: .rejected, detail: "「\(name)」没有在运行(可用 list_apps 看正在运行的应用)")
        case .many(let candidates) where Set(candidates.map(\.name)).count == 1:
            return ToolResult(effect: .rejected, detail: "「\(name)」有 \(candidates.count) 个同名实例在运行,分不清关哪个,请让用户自己关")
        case .many(let candidates):
            return ToolResult(effect: .rejected, detail: "「\(name)」对应多个运行中的应用:\(candidates.map(\.name).joined(separator: "、")),请用完整名字")
        }
        switch await catalog.quit(app) {
        case .quit: return ToolResult(effect: .confirmed, detail: "已退出 \(app.name)")  // 轮询核实过 isTerminated
        case .pending: return ToolResult(effect: .delivered, detail: "已请求退出 \(app.name),但它还没退出——可能在等你确认是否保存;下一轮观察可确认")
        case .notSent: return ToolResult(effect: .rejected, detail: "\(app.name) 没接受退出请求(可能已在退出中)")
        }
    }

    enum Match: Equatable {
        /// 没有完全一致的;附名字里含它的(只作提示,不执行)
        case none(similar: [RunningApp])
        case one(RunningApp)
        case many([RunningApp])
    }

    /// 只认任一别名完全一致;包含匹配只用来给提示。
    static func match(_ name: String, in apps: [RunningApp]) -> Match {
        let needle = name.lowercased()
        let exact = apps.filter { $0.aliases.contains(needle) }
        switch exact.count {
        case 0: return .none(similar: apps.filter { $0.aliases.contains { $0.contains(needle) } })
        case 1: return .one(exact[0])
        default: return .many(exact)
        }
    }
}
