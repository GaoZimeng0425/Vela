import Foundation

/// 插件从哪来。只认 github.com 与本机文件夹(设计 e.1)
public enum PluginSource: Sendable, Equatable {
    public struct GitHub: Sendable, Equatable {
        /// owner/repo
        public let repo: String
        /// 仓库里的子目录,根是空字符串
        public let path: String
        public let ref: String?
        /// 装的时候定下的提交号
        public let commit: String?

        public init(repo: String, path: String = "", ref: String? = nil, commit: String? = nil) {
            self.repo = repo
            self.path = path
            self.ref = ref
            self.commit = commit
        }
    }

    case github(GitHub)
    case folder(String)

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

    /// 网址里域名之后的部分。分支名带斜杠时分不清到哪为止,只取第一段当 ref
    private static func web(_ tail: Substring) -> Result<PluginSource, AddressError> {
        var parts = tail.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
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
        let pathIsSafe = path.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        guard plain(owner, "-"), plain(repo, "-_."), refIsSafe, pathIsSafe else { return .failure(.unreadable) }
        return .success(.github(GitHub(repo: "\(owner)/\(repo)", path: path.joined(separator: "/"), ref: ref)))
    }

    /// 给人看的来源
    public var label: String {
        switch self {
        case let .github(source): source.path.isEmpty ? source.repo : "\(source.repo)/\(source.path)"
        case let .folder(path): path
        }
    }
}
