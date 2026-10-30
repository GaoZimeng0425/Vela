import AppKit
import Foundation
import AgentCore

// MARK: - 应用目录(注入点:真实现读系统,测试注入假目录)

/// 一个正在运行的应用(只含普通前台类应用,即 Dock 里有图标的那些)。
public struct RunningApp: Sendable, Equatable {
    public let pid: pid_t
    /// 显示名(系统本地化名,如「备忘录」)
    public let name: String
    /// 可匹配的名字(全小写):显示名、包文件名、Info.plist 名、中文名
    public let aliases: Set<String>
    /// 当前前台应用
    public let isActive: Bool

    public init(pid: pid_t, name: String, aliases: Set<String>, isActive: Bool) {
        self.pid = pid
        self.name = name
        self.aliases = aliases
        self.isActive = isActive
    }
}

public protocol AppCataloging: Sendable {
    /// 本机已安装应用的显示名(已排序去重)
    func installedApps() async -> [String]
    /// 正在运行的普通应用(不含 Vela 自己)
    func runningApps() async -> [RunningApp]
    /// 正常退出(等同 ⌘Q,应用自己会提示保存;绝不强制)。true = 已退出;false = 请求已发但还没退
    func quit(_ app: RunningApp) async -> Bool
}

/// 真实现:已安装 = 扫常见应用目录(一层);运行中 = NSWorkspace;退出 = NSRunningApplication.terminate。
public struct SystemAppCatalog: AppCataloging {
    static let roots: [URL] = [
        "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
    ].map { URL(fileURLWithPath: $0) } + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]

    /// 退出后最多等多久确认(应用弹保存对话框时不会在这之内退)
    private let quitWait: Duration

    public init(quitWait: Duration = .seconds(3)) {
        self.quitWait = quitWait
    }

    public func installedApps() async -> [String] {
        let fm = FileManager.default
        var names = Set<String>()
        for root in Self.roots {
            // 不用 .skipsHiddenFiles:/Applications/Safari.app 是带 hidden 标记的系统链接,会被一起跳过
            guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            else { continue }
            for url in entries where url.pathExtension == "app" && !url.lastPathComponent.hasPrefix(".") {
                names.insert(Self.displayName(of: url))
            }
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func runningApps() async -> [RunningApp] {
        await MainActor.run {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            return NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID && !$0.isTerminated }
                .map { app in
                    let name = app.localizedName ?? app.bundleURL.map(Self.displayName(of:)) ?? "pid \(app.processIdentifier)"
                    var aliases: Set<String> = [name.lowercased()]
                    if let url = app.bundleURL {
                        aliases.formUnion(OpenAppTool.nameAliases(of: url))
                        aliases.insert(Self.displayName(of: url).lowercased())
                    }
                    return RunningApp(pid: app.processIdentifier, name: name, aliases: aliases, isActive: app.isActive)
                }
        }
    }

    public func quit(_ app: RunningApp) async -> Bool {
        let requested = await MainActor.run {
            NSRunningApplication(processIdentifier: app.pid)?.terminate() ?? false
        }
        guard requested else { return false }
        let deadline = ContinuousClock.now + quitWait
        while ContinuousClock.now < deadline {
            let gone = await MainActor.run { NSRunningApplication(processIdentifier: app.pid)?.isTerminated ?? true }
            if gone { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// 系统显示名(Finder 里看到的,含中文本地化,如 Safari →「Safari浏览器」),去掉 .app 后缀。
    /// 已安装列表只给显示名;按英文名找靠 query 的包含匹配,运行中标记靠别名。
    static func displayName(of url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}

// MARK: - list_apps

/// list_apps:列出正在运行的应用,或本机已安装的应用(可按关键词过滤)。只读,不需放行。
public struct ListAppsTool: AgentTool {
    public let name = "list_apps"
    public let description = "列出应用名:kind=running(默认)= 正在运行的应用(标出前台);kind=installed = 本机已安装的应用(标出正在运行的)。装得多时用 query 按名字过滤"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "kind", description: "running(默认)或 installed", required: false),
        ToolParam(type: "string", name: "query", description: "名字关键词(不分大小写,可省)", required: false),
    ]
    /// 一次最多列多少个名字(超出提示用 query 缩小)
    static let limit = 200

    private let catalog: any AppCataloging

    public init(catalog: any AppCataloging = SystemAppCatalog()) {
        self.catalog = catalog
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        let kind = nonEmpty(call.string("kind"))?.lowercased() ?? "running"
        let query = nonEmpty(call.string("query"))
        let needle = query?.lowercased()
        let running = await catalog.runningApps()
        switch kind {
        case "running":
            let apps = running.filter { app in needle.map { n in app.aliases.contains { $0.contains(n) } } ?? true }
            return .success(Self.render(
                apps.map { $0.isActive ? "\($0.name)(前台)" : $0.name },
                title: "运行中的应用", query: query, emptyScope: "运行中的应用"))
        case "installed":
            let runningNames = Set(running.flatMap(\.aliases))
            let names = await catalog.installedApps().filter { name in needle.map { name.lowercased().contains($0) } ?? true }
            return .success(Self.render(
                names.map { runningNames.contains($0.lowercased()) ? "\($0)(运行中)" : $0 },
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
public struct QuitAppTool: AgentTool {
    public let name = "quit_app"
    public let description = "退出一个正在运行的应用(正常退出,有未保存内容时应用会自己提示保存;不强制退出)。关应用用这个,不要切到前台再按 cmd+q"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "应用名,如 微信/Safari/备忘录"),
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
        case .none:
            return .failure("「\(name)」没有在运行(可用 list_apps 看正在运行的应用)")
        case .many(let candidates):
            return .failure("「\(name)」对应多个运行中的应用:\(candidates.map(\.name).joined(separator: "、")),请用完整名字")
        }
        if await catalog.quit(app) { return .success("已退出 \(app.name)") }
        return .success("已请求退出 \(app.name),但它还没退出——可能在等你确认是否保存;下一轮观察可确认")
    }

    enum Match: Equatable {
        case none
        case one(RunningApp)
        case many([RunningApp])
    }

    /// 名字完全一致(任一别名)优先;否则别名包含关键词,唯一才算命中。
    static func match(_ name: String, in apps: [RunningApp]) -> Match {
        let needle = name.lowercased()
        let exact = apps.filter { $0.aliases.contains(needle) }
        let pool = exact.isEmpty ? apps.filter { $0.aliases.contains { $0.contains(needle) } } : exact
        switch pool.count {
        case 0: return .none
        case 1: return .one(pool[0])
        default: return .many(pool)
        }
    }
}
