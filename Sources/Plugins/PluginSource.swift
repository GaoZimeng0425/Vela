import Foundation

/// 添加的单位:GitHub 上的一个仓库,或本机的一个文件夹
public enum PluginRepository: Hashable, Sendable {
    /// owner/repo
    case github(String)
    /// 仓库根目录
    case folder(String)

    /// GitHub 的名字不分大小写
    public func isSame(as other: PluginRepository) -> Bool {
        switch (self, other) {
        case let (.github(mine), .github(theirs)): mine.caseInsensitiveCompare(theirs) == .orderedSame
        case let (.folder(mine), .folder(theirs)): mine == theirs
        default: false
        }
    }
}

/// 插件从哪来。只认 github.com 与本机文件夹(设计 e.1)
public enum PluginSource: Sendable, Equatable {
    public struct GitHub: Sendable, Equatable {
        /// owner/repo
        public let repo: String
        /// 仓库里的子目录,根是空字符串。刚从网址认出来、还没向远端对过时,带斜杠的 ref 后半截也在这里
        public let path: String
        public let ref: String?
        /// 装的时候定下的提交号
        public let commit: String?

        /// 添加时只要了仓库里的这个目录;更新时照旧只看它。整个仓库是 nil
        public let scope: String?

        public init(repo: String, path: String = "", ref: String? = nil, commit: String? = nil, scope: String? = nil) {
            self.repo = repo
            self.path = path
            self.ref = ref
            self.commit = commit
            self.scope = scope
        }
    }

    case github(GitHub)
    /// 插件所在的目录;`repository` 是它所属仓库的根,nil = 仓库就是它自己
    case folder(String, repository: String? = nil)

    public var repository: PluginRepository {
        switch self {
        case let .github(source): .github(source.repo)
        case let .folder(path, root): .folder(root ?? path)
        }
    }

    public enum AddressError: Error, Equatable, Sendable {
        case unreadable, otherSite

        public var message: String {
            switch self {
            case .unreadable: "看不懂这个地址。写成 owner/repo,或贴 GitHub 上的网址。"
            case .otherSite: "只支持 github.com。别处的仓库先克隆到本机,再用「添加本机文件夹」。"
            }
        }
    }

    /// 认用户填的地址。`/` 与 `~/` 开头的是本机文件夹
    public static func parse(_ input: String, home: String) -> Result<PluginSource, AddressError> {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return .failure(.unreadable) }
        if text.hasPrefix("/") { return .success(.folder(URL(fileURLWithPath: text).standardizedFileURL.path)) }
        if text.hasPrefix("~/") { return parse(home + text.dropFirst(), home: home) }
        if text.hasPrefix("https://github.com/") { return web(text.dropFirst("https://github.com/".count)) }
        if text.hasPrefix("github.com/") { return web(text.dropFirst("github.com/".count)) }
        if text.contains("://") { return .failure(.otherSite) }
        return short(text)
    }

    /// owner/repo 或 owner/repo@ref
    private static func short(_ text: String) -> Result<PluginSource, AddressError> {
        let pieces = text.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let parts = pieces[0].unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
        let ref = pieces.count > 1 ? String(pieces[1]) : nil
        guard parts.count == 2 else { return .failure(.unreadable) }
        return make(owner: parts[0], repo: parts[1], ref: ref, path: [])
    }

    /// 网址里域名之后的部分。分支名带斜杠时在这里分不清到哪为止:第一段记作 ref,其余记作目录,拉取时对着远端的名字重切
    private static func web(_ tail: Substring) -> Result<PluginSource, AddressError> {
        // 先解百分号再查 `..` 这些:`%2e%2e` 解出来照样要拒
        guard let decoded = String(tail).removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return .failure(.unreadable) }
        var parts = decoded.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
        if parts.last == "" { parts.removeLast() }
        guard parts.count == 2 || (parts.count >= 4 && parts[2] == "tree") else { return .failure(.unreadable) }
        let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        return make(owner: parts[0], repo: repo, ref: parts.count > 2 ? parts[3] : nil, path: Array(parts.dropFirst(4)))
    }

    private static func make(owner: String, repo: String, ref: String?, path: [String]) -> Result<PluginSource, AddressError> {
        func plain(_ text: String, _ extra: String) -> Bool {
            !text.isEmpty && !text.hasPrefix("-") && text != "." && text != ".."
                && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
        }
        let refIsSafe = ref.map { plain($0, "-_./+") && !$0.contains("..") } ?? true
        // `.git` 里是仓库自己的配置,不许当插件目录
        let pathIsSafe = path.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }
        guard plain(owner, "-"), plain(repo, "-_."), refIsSafe, pathIsSafe else { return .failure(.unreadable) }
        return .success(.github(GitHub(repo: "\(owner)/\(repo)", path: path.joined(separator: "/"), ref: ref)))
    }

    /// 给人看的来源
    public var label: String {
        switch self {
        case let .github(source): source.path.isEmpty ? source.repo : "\(source.repo)/\(source.path)"
        case let .folder(path, _): path
        }
    }
}
