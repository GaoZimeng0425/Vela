import Foundation

/// 工具目录(系统提示词用;单一事实源,Brain 的工具契约从这里来)。
/// M2 spike 只放一个;九件套按 ADR-0009 逐票扩充。
public enum ToolCatalog {
    /// 大脑可见的目录描述(喂给系统提示词)。
    public static let description = """
    - open_app:打开 macOS 应用。args:{"name": 应用名,如 "微信"/"Safari"/"备忘录"(系统会按名字找 app)}
    """

    /// 已注册的工具名(执行前校验;大脑幻觉出目录外的工具直接拒绝)。
    public static let known: Set<String> = ["open_app"]
}

/// 待执行动作(大脑决策的执行投影)。
public struct AgentAction: Sendable, Equatable {
    public let tool: String
    public let args: [String: String]

    public init(tool: String, args: [String: String]) {
        self.tool = tool
        self.args = args
    }
}

/// 工具执行结果。
public struct ToolResult: Sendable, Equatable {
    public let ok: Bool
    /// 人话结果(面板播报用)
    public let detail: String

    public init(ok: Bool, detail: String) {
        self.ok = ok
        self.detail = detail
    }

    public static func success(_ detail: String) -> ToolResult { ToolResult(ok: true, detail: detail) }
    public static func failure(_ detail: String) -> ToolResult { ToolResult(ok: false, detail: detail) }
}

/// 工具执行抽象(ADR-0001;单测注入假执行器)。
public protocol ToolExecuting: Sendable {
    /// 校验并执行动作。目录外工具/参数缺失返回 failure,绝不抛错(编排层好处理)。
    func execute(_ action: AgentAction) async -> ToolResult
}

/// spike 执行器:只认 `open_app`,经 `/usr/bin/open -a` 启动(Process 参数数组,
/// 无 shell 拼接,天然免注入)。
public struct OpenAppExecutor: ToolExecuting {
    /// 实际拉起 app 的抽象(真实现跑 /usr/bin/open;单测记录)。
    public typealias AppOpening = @Sendable (_ name: String) async -> Bool

    private let opener: AppOpening

    public init(opener: @escaping AppOpening = Self.openViaCLI) {
        self.opener = opener
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard ToolCatalog.known.contains(action.tool) else {
            return .failure("未知工具:\(action.tool)")
        }
        guard let name = action.args["name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return .failure("open_app 缺少应用名")
        }
        // 名字里的路径分隔符没有任何合法场景,直接拒绝(防御性;Process 本就不走 shell)
        guard !name.contains("/") else {
            return .failure("应用名不合法")
        }
        let launched = await opener(name)
        return launched
            ? .success("已打开 \(name)")
            : .failure("找不到应用「\(name)」")
    }

    /// `/usr/bin/open -a <name>`:按名字解析 app;失败再扫应用目录做
    /// 文件名/Bundle 显示名(含本地化中文名)双向匹配,命中后按路径打开。
    @Sendable public static func openViaCLI(_ name: String) async -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", name]
        do {
            try await process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 { return true }
        } catch {}
        // 兜底 1:本地目录解析(open -a 认英文名,认不了「微信」这类本地化显示名)
        if let path = resolveAppPath(named: name) { return await openPath(path) }
        // 兜底 2:Spotlight 按显示名查(系统 App 的中文名只在 LaunchServices/Spotlight 索引里,
        // bundle 内没有 InfoPlist.strings)
        if let path = spotlightAppPath(named: name) { return await openPath(path) }
        return false
    }

    @Sendable static func openPath(_ path: String) async -> Bool {
        let byPath = Process()
        byPath.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        byPath.arguments = [path]
        do {
            try await byPath.run()
            byPath.waitUntilExit()
            return byPath.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Spotlight 显示名查询:`mdfind "kMDItemDisplayName == 'X' && kMDItemContentType == app"`。
    /// 首个 .app 路径即答案。
    @Sendable static func spotlightAppPath(named name: String) -> String? {
        // 单引号名里的单引号转义(mdfind 谓词语法);应用名场景罕见,防御性处理
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        let query = "kMDItemDisplayName == '\(escaped)' && kMDItemContentType == 'com.apple.application-bundle'"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = [query]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return out.split(separator: "\n").first { $0.hasSuffix(".app") }.map(String.init)
        } catch {
            return nil
        }
    }

    /// 应用目录扫描解析:文件名(去 .app)、Info.plist 显示名/包名、
    /// 以及 zh 本地化 InfoPlist.strings 里的中文名(微信/备忘录这类),大小写不敏感;
    /// 相等优先立返,包含次之(短名优先)。
    /// `roots` 参数化供单测注入。
    static func resolveAppPath(
        named name: String,
        roots: [URL] = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
    ) -> String? {
        let needle = name.lowercased()
        var containsHit: (URL, Int)?
        for root in roots {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            else { continue }
            for appURL in entries where appURL.pathExtension == "app" {
                let aliases = Self.nameAliases(of: appURL)
                if aliases.contains(needle) { return appURL.path }
                if let hit = aliases.first(where: { $0.contains(needle) }) {
                    if containsHit == nil || hit.count < containsHit!.1 { containsHit = (appURL, hit.count) }
                }
            }
        }
        return containsHit?.0.path
    }

    /// 一个 app 的全部可匹配名字(全小写):文件名、Info.plist 显示/包名、zh 本地化名。
    static func nameAliases(of appURL: URL) -> Set<String> {
        var aliases: Set<String> = [appURL.deletingPathExtension().lastPathComponent.lowercased()]
        let bundle = Bundle(url: appURL)
        let infoKeys = ["CFBundleDisplayName", "CFBundleName"]
        if let bundle {
            for key in infoKeys {
                if let v = bundle.object(forInfoDictionaryKey: key) as? String { aliases.insert(v.lowercased()) }
            }
            // 中文名在 zh_CN.lproj/InfoPlist.strings(系统 App 的「备忘录」「音乐」等)
            for lproj in ["zh_CN.lproj", "zh-Hans.lproj", "zh-Hans-CN.lproj"] {
                let stringsURL = appURL
                    .appendingPathComponent("Contents/Resources/\(lproj)/InfoPlist.strings")
                guard let data = try? Data(contentsOf: stringsURL),
                      let dict = try? PropertyListSerialization.propertyList(
                          from: data, options: [], format: nil) as? [String: String]
                else { continue }
                for key in infoKeys {
                    if let v = dict[key] { aliases.insert(v.lowercased()) }
                }
            }
        }
        return aliases
    }
}
