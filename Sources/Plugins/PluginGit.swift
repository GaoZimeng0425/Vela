import Foundation
import ProcessRunner

/// 拉插件仓库用的 git(设计 e.1):干净的环境、不读任何人的 git 配置、只许指定的协议,总时限与大小上限
struct PluginGit: Sendable {
    struct Limits: Sendable {
        var time: Duration = .seconds(120)
        var bytes = 200 << 20
        var files = 20000
    }

    /// ls-remote 与 ls-tree 的输出上限;顶到了就当太多,不拿半截当全部
    static let outputLimit = 16 << 20

    var executable = "/usr/bin/git"
    /// 产品里只有 https;测试放行本机假仓库的 file
    var protocolName = "https"
    var remote: @Sendable (_ repo: String) -> String = { "https://github.com/\($0).git" }
    var limits = Limits()
    var isAvailable: @Sendable () async -> Bool = { await PluginGit.hasDeveloperTools() }

    /// 没装命令行工具时 /usr/bin/git 只是个弹安装框的壳,所以先问 xcode-select
    static func hasDeveloperTools() async -> Bool {
        guard let probe = try? SystemProcess(executable: "/usr/bin/xcode-select", arguments: ["-p"]),
              let output = try? await probe.output(within: .seconds(10))
        else { return false }
        return output.exitCode == 0
    }

    /// 跑一条。`scratch` 当 HOME;`watching` 给了就每半秒量一次,超了大小停掉
    func run(_ arguments: [String], scratch: URL, deadline: ContinuousClock.Instant,
             watching: URL? = nil) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let remaining = deadline - .now
        guard remaining > .zero else { throw timedOut }
        // env -i:Vela 自己环境里的 GIT_DIR、GIT_TEMPLATE_DIR 这些一个都不带进去
        let process = try SystemProcess(
            executable: "/usr/bin/env",
            arguments: ["-i"] + environment(scratch) + [executable] + Self.settings(protocolName) + arguments,
            outputLimitBytes: Self.outputLimit
        )
        do {
            return try await withThrowingTaskGroup(of: ProcessOutput?.self) { group in
                group.addTask { try await process.output(within: remaining) }
                if let watching {
                    group.addTask {
                        while Self.size(of: watching) <= limits.bytes {
                            try await Task.sleep(for: .milliseconds(500))
                        }
                        throw tooLarge
                    }
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let output = first else { throw CancellationError() }
                return output
            }
        } catch ProcessRunError.timedOut {
            throw timedOut
        }
    }

    var timedOut: PluginStoreError {
        .repository("\(limits.time.components.seconds) 秒没拉完,停了。")
    }

    var tooLarge: PluginStoreError {
        .repository("超过 \(limits.bytes >> 20) MB,没有装。")
    }

    private func environment(_ scratch: URL) -> [String] {
        let proxies = ProcessInfo.processInfo.environment.filter {
            ["http_proxy", "https_proxy", "all_proxy", "no_proxy"].contains($0.key.lowercased())
        }
        let fixed = [
            "HOME": scratch.path, "XDG_CONFIG_HOME": scratch.path, "PATH": "/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "/usr/bin/false", "GIT_LFS_SKIP_SMUDGE": "1", "GIT_ALLOW_PROTOCOL": protocolName,
        ]
        return proxies.merging(fixed) { _, ours in ours }.map { "\($0.key)=\($0.value)" }.sorted()
    }

    private static func settings(_ protocolName: String) -> [String] {
        [
            "core.hooksPath=/dev/null", "core.symlinks=false", "core.autocrlf=false", "core.fsmonitor=false",
            "core.attributesFile=/dev/null", "credential.helper=", "http.followRedirects=false",
            "protocol.allow=never", "protocol.\(protocolName).allow=always", "submodule.recurse=false",
            "transfer.fsckObjects=true",
        ].flatMap { ["-c", $0] }
    }

    static func size(of directory: URL) -> Int {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        var total = 0
        while let url = files?.nextObject() as? URL {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        return total
    }
}
