import Foundation
import ProcessRunner
import TestTempRoot
@testable import Plugins

func temporary(_ name: String = "repository") throws -> URL {
    let url = TestTempRoot.url.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

func put(_ root: URL, _ files: [String: String]) throws {
    for (path, content) in files {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }
}

/// 一个插件目录里的清单与脚本
func pluginFiles(_ name: String, at folder: String = "", command: String = "/bin/cat") -> [String: String] {
    let prefix = folder.isEmpty ? "" : folder + "/"
    return [
        prefix + ".claude-plugin/plugin.json": #"{"name":"\#(name)","services":{"s":{"command":"\#(command)"}}}"#,
        prefix + "run.sh": "#!/bin/sh\ncat\n",
    ]
}

/// 本机的假仓库。git 的配置一律不读
struct FakeRemote {
    let url: URL

    init() async throws {
        url = try temporary("remote")
        try await git("init", "--quiet", "--initial-branch=main")
        try await git("config", "uploadpack.allowReachableSHA1InWant", "true")
    }

    @discardableResult
    func git(_ arguments: String...) async throws -> String {
        let process = try SystemProcess(
            executable: "/usr/bin/env",
            arguments: ["-i", "PATH=/usr/bin:/bin", "HOME=\(url.path)", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
                        "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@example.invalid", "GIT_COMMITTER_NAME=t",
                        "GIT_COMMITTER_EMAIL=t@example.invalid", "/usr/bin/git", "-C", url.path] + arguments
        )
        let output = try await process.output(within: .seconds(60))
        guard output.exitCode == 0 else { throw PluginStoreError.repository(output.stderr) }
        return output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func commit(_ files: [String: String]) async throws -> String {
        try put(url, files)
        try await git("add", "--all")
        try await git("commit", "--quiet", "--allow-empty", "-m", "c")
        return try await git("rev-parse", "HEAD")
    }

    var fetcher: PluginFetcher {
        var fetcher = PluginFetcher()
        let address = url.absoluteString
        fetcher.git.protocolName = "file"
        fetcher.git.remote = { _ in address }
        return fetcher
    }
}

/// 假的废纸篓:挪进临时目录,不碰真的
func fakeTrash() throws -> (url: URL, trash: @Sendable (URL) throws -> Void) {
    let bin = try temporary("trash")
    return (bin, { try FileManager.default.moveItem(at: $0, to: bin.appendingPathComponent($0.lastPathComponent)) })
}

func trashed(_ bin: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: bin.path)) ?? []).sorted()
}

func github(_ ref: String? = nil, path: String = "") -> PluginSource {
    .github(PluginSource.GitHub(repo: "o/r", path: path, ref: ref))
}
