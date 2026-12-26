import CFNetwork
import Foundation
import ProcessRunner

/// 拉插件仓库用的 git(设计 e.1):干净的环境、不读任何人的 git 配置、只许指定的协议,总时限与大小上限
struct PluginGit: Sendable {
    struct Limits: Sendable {
        var time: Duration = .seconds(120)
        var bytes = 200 << 20
        var files = 20000
    }

    struct Proxy: Equatable {
        let host: String
        let port: Int
    }

    /// ls-remote 与 ls-tree 的输出上限;顶到了就当太多,不拿半截当全部
    static let outputLimit = 16 << 20

    var executable = "/usr/bin/git"
    /// 产品里只有 https;测试放行本机假仓库的 file
    var protocolName = "https"
    var remote: @Sendable (_ repo: String) -> String = { "https://github.com/\($0).git" }
    var limits = Limits()
    var isAvailable: @Sendable () async -> Bool = { await PluginGit.hasDeveloperTools() }
    var systemProxy: @Sendable () -> Proxy? = { PluginGit.currentSystemProxy() }
    var inherited: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }

    /// 从访达启动的应用环境里没有 https_proxy,系统自带的 git 又不读系统代理:这里替它取
    static func currentSystemProxy() -> Proxy? {
        let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]
        return settings.flatMap(proxy)
    }

    static func proxy(from settings: [String: Any]) -> Proxy? {
        guard settings[kCFNetworkProxiesHTTPSEnable as String] as? Int == 1,
              let host = settings[kCFNetworkProxiesHTTPSProxy as String] as? String, !host.isEmpty,
              let port = settings[kCFNetworkProxiesHTTPSPort as String] as? Int
        else { return nil }
        return Proxy(host: host, port: port)
    }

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

    /// git 拿到的全部环境变量
    func environment(_ scratch: URL) -> [String] {
        var proxies = inherited().filter {
            ["http_proxy", "https_proxy", "all_proxy", "no_proxy"].contains($0.key.lowercased())
        }
        if let proxy = systemProxy() {
            // 大小写两种写法并存时以系统的为准
            proxies = proxies.filter { $0.key.lowercased() != "https_proxy" }
            let host = proxy.host.contains(":") ? "[\(proxy.host)]" : proxy.host
            proxies["https_proxy"] = "http://\(host):\(proxy.port)"
        }
        let fixed = [
            "HOME": scratch.path, "XDG_CONFIG_HOME": scratch.path, "PATH": "/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "/usr/bin/false", "GIT_LFS_SKIP_SMUDGE": "1", "GIT_ALLOW_PROTOCOL": protocolName,
        ]
        return proxies.merging(fixed) { _, ours in ours }.map { "\($0.key)=\($0.value)" }.sorted()
    }

    static func settings(_ protocolName: String) -> [String] {
        // 只用 HTTP/1.1:有的本机代理转 HTTP/2 时,请求头发完就一直没有回应
        [
            "core.hooksPath=/dev/null", "core.symlinks=false", "core.autocrlf=false", "core.fsmonitor=false",
            "core.attributesFile=/dev/null", "credential.helper=", "http.followRedirects=false", "http.version=HTTP/1.1",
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
