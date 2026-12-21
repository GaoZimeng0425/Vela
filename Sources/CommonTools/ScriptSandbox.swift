import Foundation
import ProcessRunner

/// 跑脚本子进程的 Seatbelt 沙箱(ADR-0025 第 6 节「二期·甲」,2026-12-22):只封敏感路径的写,
/// 其余照旧——读不封、网不封、别处的写不封。拦的是被改了就能绕开 Vela 自己防线的路径:
/// ~/.vela 里的「始终允许」清单 / hooks / mcp / agent 配置,凭据目录(~/.ssh ~/.gnupg ~/.aws),
/// 钥匙串与 LaunchAgents(同用户进程最常见的提权 / 持久化路),以及登录 shell 的启动文件
/// (改一行,用户下次自己开的交互 shell 就在沙箱外把它跑起来,沙箱等于没有)。
///
/// 怎么套:`sandbox-exec -p <profile> <shell> -l -c <命令>`——命令照旧作为单独一个 argv 元素交给
/// SystemProcess,不拼进任何字符串。profile 用 `(allow default)` 加 `(deny file-write* …)`:
/// 不写 allow 的话默认全拒(连 exec 都起不来,本机实测)。
///
/// 套不上(sandbox-exec 不在 / 自检不过)时退回不套:命令照旧能跑,经 `announce` 报一次
/// (装配处接到状态浮窗与调试日志);不让命令因为沙箱本身起不来而全挂。
/// 逃生口:环境变量 `VELA_SCRIPT_SANDBOX=0` 显式关掉(调试用;第一次用时读一次,之后这份决定全程不变)。
/// 弃用提示:本机(macOS 27.2)sandbox-exec 对 `-p` 不往 stderr 打任何弃用行,回读输出不用剥。
final class ScriptSandbox: @unchecked Sendable {
    /// 自检用的命令:这份 profile 起得来它(退出 0)才算套上
    private static let defaultCheckCommand = "/usr/bin/true"

    /// 决定:套(记下可执行与 profile)或不套
    private enum Plan {
        case enabled(executable: String, profile: String)
        case off
    }

    private let executable: String
    private let checkCommand: String
    private let environment: [String: String]
    private let profile: String
    private let announce: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var plan: Plan?
    private var reportedFallback = false

    init(
        executable: String = "/usr/bin/sandbox-exec",
        check: String = ScriptSandbox.defaultCheckCommand,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        announce: (@Sendable (String) -> Void)? = nil
    ) {
        self.executable = executable
        self.checkCommand = check
        self.environment = environment
        self.profile = Self.profile(home: home)
        self.announce = announce
    }

    /// 这条命令的启动目标:套得上返回 sandbox-exec 的 argv,套不上退回 shell 本身。
    /// 首次调用现做自检(一份 profile 跑一条 /usr/bin/true),之后这份决定全程复用;
    /// 并发首跑最多把自检做两遍,结果一致。
    func launch(of shell: String, command: String) async -> (executable: String, arguments: [String]) {
        if let settled = lock.withLock({ plan }) {
            return target(for: settled, shell: shell, command: command)
        }
        let settled = await decide()
        lock.withLock { plan = settled }
        return target(for: settled, shell: shell, command: command)
    }

    private func target(for settled: Plan, shell: String, command: String) -> (executable: String, arguments: [String]) {
        switch settled {
        case .enabled(let sandboxExec, let profile):
            return (sandboxExec, ["-p", profile, shell, "-l", "-c", command])
        case .off:
            return (shell, ["-l", "-c", command])
        }
    }

    private func decide() async -> Plan {
        // 逃生口:用户显式关掉,不算「套不上」,不报
        if environment["VELA_SCRIPT_SANDBOX"] == "0" { return .off }
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            fallback("没找到 \(executable)")
            return .off
        }
        do {
            let probe = try SystemProcess(executable: executable, arguments: ["-p", profile, checkCommand], mergeOutput: true)
            let output = try await probe.output(within: .seconds(10))
            guard output.exitCode == 0 else {
                fallback("自检没过(\(checkCommand) 退出 \(output.exitCode))")
                return .off
            }
        } catch {
            fallback("自检起不来:\(error.localizedDescription)")
            return .off
        }
        return .enabled(executable: executable, profile: profile)
    }

    /// 退回前往外报一次:报过就不再报(多个 runner 各有一份沙箱时也不刷屏)
    private func fallback(_ reason: String) {
        let first = lock.withLock { () -> Bool in
            if reportedFallback { return false }
            reportedFallback = true
            return true
        }
        guard first else { return }
        announce?("跑脚本的沙箱这次没套上(\(reason)),命令照旧能跑、不封敏感路径的写;调试可用 VELA_SCRIPT_SANDBOX=0 显式关掉")
    }

    // MARK: - profile

    /// 封写的路径表(只此一处;ADR-0025 二期·甲,2026-12-22 定)。
    /// 目录:Vela 的配置与凭据 + 同用户进程最常见的提权 / 持久化路;文件:登录 shell 的启动文件
    static let protectedDirectories = [".vela", ".ssh", ".gnupg", ".aws", "Library/Keychains", "Library/LaunchAgents"]
    static let protectedFiles = [".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout",
                                 ".bashrc", ".bash_profile", ".bash_login", ".profile"]

    /// SBPL:允许一切,只对敏感路径封写(`file-write*`:新建、追加、改名、删除都算写)。
    /// 路径必须用内核看到的真实路径匹配:/var/… 要写成 /private/var/… 才拦得住(本机实测)。
    /// URL 的 resolvingSymlinksInPath 会把 /private 前缀剥回去(本机实测),所以用 realpath(3)
    static func profile(home: URL) -> String {
        let root = canonicalPath(of: home.path)
        let denies = (protectedDirectories.map { "(subpath \"\(root)/\($0)\")" }
                      + protectedFiles.map { "(literal \"\(root)/\($0)\")" })
            .map { "  \($0)" }
            .joined(separator: "\n")
        return """
        (version 1)
        (allow default)
        (deny file-write*
        \(denies))
        """
    }

    /// realpath(3) 规范化(逐级解析符号链接,给内核匹配用);解析不了就原样交回。
    /// realpath 只认已有的路径:还不存在的,把存在的最近一层解析了,剩下的原样接回去
    static func canonicalPath(of path: String) -> String {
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
