import Foundation
import ProcessRunner

/// 从远端拿一份指定提交的文件(设计 e.1):先把 ref 定成提交号,之后只认号
struct PluginFetcher: Sendable {
    var git = PluginGit()

    /// 一次拉取共用一个总时限
    func deadline() -> ContinuousClock.Instant {
        .now + git.limits.time
    }

    func resolve(repo: String, ref: String?, path: String, scratch: URL,
                 deadline: ContinuousClock.Instant) async throws -> PluginRemoteRefs.Resolved {
        guard await git.isAvailable() else {
            // 探到一半被取消的不是没装
            try Task.checkCancellation()
            throw PluginStoreError.repository("这台 Mac 上没有 git。在终端运行 xcode-select --install,装好再试。")
        }
        let listing = try await git.run(["ls-remote", "--", git.remote(repo)], scratch: scratch, deadline: deadline)
        guard listing.exitCode == 0 else { throw Self.unreachable(listing.stderr) }
        guard listing.stdout.utf8.count < PluginGit.outputLimit else {
            throw PluginStoreError.repository("仓库的分支和标签太多,没有装。")
        }
        return try PluginRemoteRefs(listing: listing.stdout).resolve(ref: ref, path: path)
    }

    /// 检出到 `directory`(还不存在)。到这里为止没有运行过仓库里的任何东西
    func checkout(repo: String, commit: String, into directory: URL, scratch: URL,
                  deadline: ContinuousClock.Instant) async throws {
        func run(_ arguments: [String], watching: URL? = nil) async throws -> String {
            let output = try await git.run(["-C", directory.path] + arguments, scratch: scratch,
                                           deadline: deadline, watching: watching)
            guard output.exitCode == 0 else { throw Self.failed(output.stderr) }
            return output.stdout
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 空模板:模板目录里的钩子不带进来
        _ = try await run(["init", "--quiet", "--template="])
        _ = try await run(["fetch", "--quiet", "--depth", "1", "--no-tags", "--", git.remote(repo), commit], watching: directory)
        guard PluginGit.size(of: directory) <= git.limits.bytes else { throw git.tooLarge }
        try check(tree: try await run(["ls-tree", "-r", "-l", "-z", commit]))
        _ = try await run(["checkout", "--quiet", "--detach", commit], watching: directory)
        let head = try await run(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let changes = try await run(["status", "--porcelain", "--ignored"])
        guard head == commit, changes.isEmpty else {
            throw PluginStoreError.repository("检出的内容和要的提交对不上,没有装。")
        }
    }

    /// 检出之前按树里记的算一遍:文件多少、展开后多大
    private func check(tree: String) throws(PluginStoreError) {
        let entries = tree.split(separator: "\0")
        var total = 0
        for entry in entries {
            // `<mode> <type> <sha> <size>\t<path>`;子模块的 size 是 -
            let size = entry.prefix { $0 != "\t" }.split(separator: " ").last
            total += size.flatMap { Int($0) } ?? 0
        }
        if entries.count > git.limits.files || tree.utf8.count >= PluginGit.outputLimit {
            throw .repository("文件超过 \(git.limits.files) 个,没有装。")
        }
        if total > git.limits.bytes { throw git.tooLarge }
    }

    private static func unreachable(_ stderr: String) -> PluginStoreError {
        let network = ["Could not resolve host", "Failed to connect", "Couldn't connect", "SSL", "timed out"]
        if network.contains(where: stderr.contains) { return .repository("连不上 GitHub:\(lastLine(stderr))") }
        return .repository("拉不到:仓库不存在、改过名,或者是私有的。私有仓库先克隆到本机,再选本机文件夹。")
    }

    private static func failed(_ stderr: String) -> PluginStoreError {
        .repository("拉取失败:\(lastLine(stderr))")
    }

    private static func lastLine(_ text: String) -> String {
        String(text.split(separator: "\n").last?.prefix(200) ?? "git 没说原因")
    }
}
