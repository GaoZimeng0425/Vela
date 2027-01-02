import Foundation

/// 只读规划档里跑的这一次(ADR-0025 第 11 节)。档位挡板定一次,门控与沙箱读同一个值:
/// 半路切档不会出现「按只读放过、按标准去跑」
public enum ReadOnlyRun {
    @TaskLocal public static var isOn = false
}

/// run_script 沙箱的目录表(ADR-0025 第 6 节),只此一处:默认哪儿都不许写,只放开这几处;
/// 「永远不许写的」盖过放开的。门控(圈里不问、写不进的直接拒)与沙箱拼规则都读它。
/// `temporary` 可换是给测试的:测试的临时家目录本身就在系统临时目录里
public struct SandboxFolders: Sendable {
    public static let systemTemporary = ["/private/tmp", "/private/var/folders"]
    /// 「始终允许」清单里可写目录的键前缀,后面是目录的真实路径
    public static let writeKeyPrefix = "script-write:"

    /// 工具的缓存与状态(照 agent-safehouse 的 toolchains,宁少勿多;版本管理器与带凭据的配置文件不放),加 Vela 的配置
    static let openDirectories = [
        ".npm", ".cache", ".bun/install/cache", ".cargo", ".gradle", ".m2", "go", ".swiftpm", ".vela",
        "Library/Caches", "Library/Logs", "Library/pnpm/store",
        "Library/org.swift.swiftpm", "Library/Developer/Xcode", "Library/Developer/CoreSimulator",
    ]

    /// 封写(插件与挂钩的沙箱也用):Vela 的配置与凭据,加同用户进程最常见的提权 / 持久化路
    public static let protectedDirectories = [".ssh", ".gnupg", ".aws", "Library/Keychains", "Library/LaunchAgents"]
    public static let protectedFiles = [
        ".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login", ".profile",
        "Library/Preferences/com.gaozimeng.vela.plist", // 权限档存在这里
        ".vela/always-allow.json", ".vela/remote-token", // 改了就等于替用户点放行
    ]
    /// run_script 另外永远不许写的:下次 git、下次开终端会跑起来的,与 Vela 自己的缓存
    static let scriptProtected = [
        ".gitconfig", ".config/git", ".cargo/bin", ".cargo/env", ".cargo/config", ".cargo/config.toml",
        ".gradle/init.d", "go/bin", "Library/Caches/com.gaozimeng.vela",
        "Library/pnpm/store/v11/links", // pnpm 全局装的命令,真身在这儿
    ]
    /// 里面写着要 Vela 拉起的程序(不在沙箱里):默认不许写,只有这一条命令申请并经放行才放开
    public static let grantable = [".vela/mcp.json", ".vela/hooks.json", ".vela/plugins"]

    public let home: String
    public let temporary: [String]

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        temporary: [String] = SandboxFolders.systemTemporary
    ) {
        self.home = Self.canonicalPath(of: home.path)
        self.temporary = temporary
    }

    public var open: [String] { temporary + Self.openDirectories.map { home + "/" + $0 } }

    /// 这条命令申请过 `requested` 之后仍不许写的
    public func never(except requested: [String] = []) -> [String] {
        let fixed = Self.protectedDirectories + Self.protectedFiles + Self.scriptProtected
        let closed = Self.grantable.map { home + "/" + $0 }.filter { !requested.contains($0) }
        return fixed.map { home + "/" + $0 } + closed
    }

    /// write_folders 里写的目录:一行一个,`~` 展开、去掉结尾的斜杠
    public func requested(in call: ToolCall) -> [String] {
        (call.string("write_folders") ?? "").split(whereSeparator: \.isNewline).compactMap { line in
            var path = line.trimmingCharacters(in: .whitespaces)
            if path == "~" || path.hasPrefix("~/") { path = home + path.dropFirst() }
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            return path.isEmpty ? nil : path
        }
    }

    public enum Answer: Equatable, Sendable {
        /// 本来就写得进,不用问
        case open
        /// 要问;`everyTime` = 没有「始终允许」
        case ask(everyTime: Bool)
        case reject(String)
    }

    public func judge(_ path: String) -> Answer {
        let real = Self.canonicalPath(of: path)
        let parts = path.split(separator: "/")
        if !path.hasPrefix("/") || parts.contains("..") || parts.contains(".") {
            return .reject("write_folders 要写绝对路径(或 ~ 开头),不带 . 与 ..:\(path)")
        }
        if path.hasPrefix("/System/Volumes/Data") { return .reject("去掉 /System/Volumes/Data 再写:\(path)") }
        if real != path { return .reject("write_folders 要写真实路径:\(path) 实际是 \(real),改成它再提") }
        if !FileManager.default.fileExists(atPath: (path as NSString).deletingLastPathComponent) {
            return .reject("上一级目录不存在:\(path)")
        }
        // 文件系统默认不分大小写:比的时候也不分
        let lower = path.lowercased()
        let within = { (folder: String) in lower == folder.lowercased() || lower.hasPrefix(folder.lowercased() + "/") }
        if let item = Self.grantable.map({ home + "/" + $0 }).first(where: within) {
            // 沙箱只认原路径本身:批了子路径也写不进
            return path == item ? .ask(everyTime: true) : .reject("\(display(path)) 不能单独申请,改成申请 \(display(item))")
        }
        if never().contains(where: within) { return .reject("\(display(path)) 永远不许脚本写,申请了也不行") }
        if open.contains(where: within) { return .open }
        let prefix = lower == "/" ? "/" : lower + "/"
        if (never() + [home]).contains(where: { ($0.lowercased() + "/").hasPrefix(prefix) }) {
            return .reject("\(display(path)) 范围太大(里面有永远不许写的东西),改成要写的那个子目录")
        }
        let restricted = [home + "/Library", "/Applications", "/opt", "/usr/local"]
        return .ask(everyTime: restricted.contains(where: within) || lower.hasPrefix(home.lowercased() + "/."))
    }

    public func display(_ path: String) -> String {
        path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// 清单里「始终允许」过的目录
    public static func granted(in rules: Set<String>) -> [String] {
        rules.filter { $0.hasPrefix(writeKeyPrefix) }.map { String($0.dropFirst(writeKeyPrefix.count)) }.sorted()
    }

    /// 清单放不放行这个键:可写目录连上级目录也算
    static func rules(_ rules: Set<String>, cover key: String) -> Bool {
        if rules.contains(key) { return true }
        guard key.hasPrefix(writeKeyPrefix) else { return false }
        return granted(in: rules).contains { key.hasPrefix(writeKeyPrefix + $0 + "/") }
    }

    /// realpath(3) 规范化(逐级解析符号链接,给内核匹配用):URL 的解析会把 /private 前缀剥回去,不能用。
    /// realpath 只认已有的路径:还不存在的,把存在的最近一层解析了,剩下的原样接回去
    public static func canonicalPath(of path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return path }
        for count in stride(from: parts.count - 1, through: 1, by: -1) {
            guard let resolved = realpath("/" + parts[..<count].joined(separator: "/"), nil) else { continue }
            defer { free(resolved) }
            return String(cString: resolved) + "/" + parts[count...].joined(separator: "/")
        }
        return path
    }
}
