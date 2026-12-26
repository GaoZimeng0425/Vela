import Foundation

/// 远端的分支与标签,和把用户写的 ref 对成提交号的规则
struct PluginRemoteRefs: Equatable {
    struct Resolved: Equatable {
        let commit: String
        /// 对上的分支、标签或提交号;跟默认分支时是 nil
        let ref: String?
        /// ref 之外剩下的目录
        let path: String
    }

    var head: String?
    var branches: [String: String] = [:]
    var tags: [String: String] = [:]

    init(head: String? = nil, branches: [String: String] = [:], tags: [String: String] = [:]) {
        self.head = head
        self.branches = branches
        self.tags = tags
    }

    /// `git ls-remote` 的输出。远端给的字不可信:提交号不是 40 位十六进制的行不认
    init(listing: String) {
        for line in listing.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, Self.isCommit(parts[0]) else { continue }
            let (commit, name) = (parts[0].lowercased(), parts[1])
            if name == "HEAD" {
                head = commit
            } else if name.hasPrefix("refs/heads/") {
                branches[String(name.dropFirst("refs/heads/".count))] = commit
            } else if name.hasPrefix("refs/tags/") {
                let tag = String(name.dropFirst("refs/tags/".count))
                if tag.hasSuffix("^{}") {
                    // 带说明的标签:要它指到的提交,不是标签对象
                    tags[String(tag.dropLast(3))] = commit
                } else if tags[tag] == nil {
                    tags[tag] = commit
                }
            }
        }
    }

    static func isCommit(_ text: String) -> Bool {
        text.utf8.count == 40 && text.allSatisfy(\.isHexDigit)
    }

    /// 网址里 ref 与目录分不开(分支名可以带斜杠):拿远端有的名字做最长前缀匹配
    func resolve(ref: String?, path: String) throws(PluginStoreError) -> Resolved {
        guard let ref else {
            guard let head else { throw .repository("这个仓库是空的。") }
            return Resolved(commit: head, ref: nil, path: path)
        }
        let parts = (path.isEmpty ? ref : "\(ref)/\(path)").split(separator: "/").map(String.init)
        if let first = parts.first, Self.isCommit(first) {
            let taken = (Array(branches.keys) + Array(tags.keys)).contains { $0.caseInsensitiveCompare(first) == .orderedSame }
            if taken { throw .repository("「\(first)」既是提交号又是分支名,分不清要哪个,没有装。") }
            if path.isEmpty, parts.count > 1 { throw .repository("仓库里没有「\(ref)」这个分支、标签或提交。") }
            return Resolved(commit: first.lowercased(), ref: first.lowercased(), path: parts.dropFirst().joined(separator: "/"))
        }
        // 没给目录(简写 `@ref`、更新时记下的名字)就得整个对上:`release/v2` 没了不能拿标签 `release` 里的 v2 目录顶
        for count in stride(from: parts.count, to: path.isEmpty ? parts.count - 1 : 0, by: -1) {
            let name = parts.prefix(count).joined(separator: "/")
            let found = Set([branches[name], tags[name]].compactMap(\.self))
            if found.count > 1 { throw .repository("「\(name)」既是分支又是标签,指的不是同一个提交,分不清要哪个,没有装。") }
            if let commit = found.first {
                return Resolved(commit: commit, ref: name, path: parts.dropFirst(count).joined(separator: "/"))
            }
        }
        throw .repository("仓库里没有「\(ref)」这个分支、标签或提交。")
    }
}
