import AgentCore
import Foundation
import ProcessRunner
import Synchronization

/// 跑脚本子进程的 Seatbelt 沙箱(ADR-0025 第 6 节「二期·甲」,2026-12-22):只封敏感路径的写,
/// 其余照旧——读不封、网不封、别处的写不封。拦的是被改了就能绕开 Vela 自己防线的路径:
/// ~/.vela 里的「始终允许」清单与手机令牌,凭据目录(~/.ssh ~/.gnupg ~/.aws),
/// 钥匙串与 LaunchAgents(同用户进程最常见的提权 / 持久化路),以及登录 shell 的启动文件
/// (改一行,用户下次自己开的交互 shell 就在沙箱外把它跑起来,沙箱等于没有),还有家目录本身
/// (整个家目录改名往返就能绕开全部封写)。
///
/// 怎么套:`sandbox-exec -p <profile> <shell> -l -c <命令>`——命令照旧作为单独一个 argv 元素交给
/// SystemProcess,不拼进任何字符串。profile 用 `(allow default)` 加 `(deny file-write* …)`:
/// 不写 allow 的话默认全拒(连 exec 都起不来,本机实测)。
///
/// 套不上(sandbox-exec 不在 / 自检不过)时退回不套:命令照旧能跑,经 `announce` 报一次
/// (装配处接到状态浮窗与调试日志);不让命令因为沙箱本身起不来而全挂。
/// 逃生口:环境变量 `VELA_SCRIPT_SANDBOX=0` 显式关掉(调试用;每个实例每次用时现读,这个决定不进共享表)。
/// 弃用提示:本机(macOS 27.2)sandbox-exec 对 `-p` 不往 stderr 打任何弃用行,回读输出不用剥。
final class ScriptSandbox: @unchecked Sendable {
    /// 自检用的命令:这份 profile 起得来它(退出 0)才算套上
    private static let defaultCheckCommand = "/usr/bin/true"

    /// 决定:套(记下可执行与 profile)或不套(`reason` 是「为什么没套上」,显式关掉时为 nil)
    private enum Plan {
        case enabled(executable: String, profile: String)
        case off(reason: String?)
    }

    private let executable: String
    private let checkCommand: String
    private let environment: [String: String]
    private let profile: String
    private let announce: (@Sendable (String) -> Void)?

    // MARK: 全进程共享的自检结果

    /// 自检与回报按进程只做一次(装配里后台命令的登记处每轮运行新建一份 runner,沙箱跟着新建;
    /// 不共享的话每轮任务多起一个自检探针、多报一次,只靠浮窗那头的节流压着)。
    /// 键是沙箱配置(executable + 自检命令 + profile),配置相同才共享——测试里各家目录各一份,互不串。
    private static let sharedPlans = Mutex<[String: Plan]>([:])
    private static let reportedKeys = Mutex<Set<String>>([])

    private var cacheKey: String { "\(executable)|\(checkCommand)|\(profile)" }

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
    /// 自检(一份 profile 跑一条 /usr/bin/true)按进程只做一次,之后各实例直接读结果;
    /// 并发首跑最多把自检做两遍,结果一致,回报仍只出一次。
    /// 自检途中任务被取消就抛 `CancellationError`(命令也不用起了):没有结论,不记进共享表,下一条命令重新自检。
    func launch(of shell: String, command: String) async throws -> (executable: String, arguments: [String]) {
        // 逃生口每个实例自己现读,在查共享表之前就短路:显式关掉只管这个实例,
        // 既不被同配置别人的「套上」带偏,也不把自己的「关」留给别人
        if environment["VELA_SCRIPT_SANDBOX"] == "0" {
            return target(for: .off(reason: nil), shell: shell, command: command)
        }
        let settled = try await Self.sharedPlan(for: self)
        return target(for: settled, shell: shell, command: command)
    }

    private static func sharedPlan(for sandbox: ScriptSandbox) async throws -> Plan {
        let key = sandbox.cacheKey
        if let cached = sharedPlans.withLock({ $0[key] }) { return cached }
        let plan = try await sandbox.decide()
        // 显式关掉的决定不进共享表(launch 已经短路过,这里是防御:真到了这里也不留)
        if case .off(nil) = plan { return plan }
        sharedPlans.withLock { $0[key] = plan }
        // 退回的报一次(全进程、按配置键):显式关掉(reason 为 nil)不算,不报
        if case .off(let reason) = plan, let reason {
            let first = reportedKeys.withLock { $0.insert(key).inserted }
            if first {
                sandbox.announce?("跑脚本的沙箱这次没套上(\(reason)),命令照旧能跑、不封敏感路径的写;调试可用 VELA_SCRIPT_SANDBOX=0 显式关掉")
            }
        }
        return plan
    }

    private func target(for settled: Plan, shell: String, command: String) -> (executable: String, arguments: [String]) {
        switch settled {
        case .enabled(let sandboxExec, let profile):
            // 命令里没直接写着要打开什么的:脚本文件里藏的 open 一并拦下
            let limited = ScriptCommand.launchesApps(command) ? profile : profile + "\n(deny lsopen)"
            return (sandboxExec, ["-p", limited, shell, "-l", "-c", command])
        case .off:
            return (shell, ["-l", "-c", command])
        }
    }

    private func decide() async throws -> Plan {
        // 逃生口在这里也拦一道(launch 已先短路过):不算「套不上」,不报;sharedPlan 不会把它写进共享表
        guard environment["VELA_SCRIPT_SANDBOX"] != "0" else { return .off(reason: nil) }
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return .off(reason: "没找到 \(executable)")
        }
        do {
            let probe = try SystemProcess(executable: executable, arguments: ["-p", profile, checkCommand], mergeOutput: true)
            let output = try await probe.output(within: .seconds(10))
            guard output.exitCode == 0 else {
                return .off(reason: "自检没过(\(checkCommand) 退出 \(output.exitCode))")
            }
        } catch let cancelled as CancellationError {
            // 是这条命令不跑了,不是沙箱起不来:当成起不来会让之后的命令都不套
            throw cancelled
        } catch {
            return .off(reason: "自检起不来:\(error.localizedDescription)")
        }
        return .enabled(executable: executable, profile: profile)
    }

    // MARK: - profile

    /// 封写的路径表(只此一处;ADR-0025 二期·甲,2026-12-22 定)。
    /// 目录:Vela 的配置与凭据 + 同用户进程最常见的提权 / 持久化路;文件:登录 shell 的启动文件
    static let protectedDirectories = [".ssh", ".gnupg", ".aws", "Library/Keychains", "Library/LaunchAgents"]
    static let protectedFiles = [".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout",
                                 ".bashrc", ".bash_profile", ".bash_login", ".profile",
                                 // 权限档存在这里
                                 "Library/Preferences/com.gaozimeng.vela.plist",
                                 // ~/.vela 里只封这两个:改了就等于替用户点放行。mcp、agent 配置这些 agent 要能替用户改(2026-12-26 用户定)
                                 ".vela/always-allow.json", ".vela/remote-token"]

    /// 只封自身(改名、删除),里面照常写:把上层目录改个名就绕开了里面那几个文件的封写与封读
    static let protectedContainers = ["Library", "Library/Preferences", ".vela"]

    /// 连读都封的:手机遥控的令牌,读到就能替用户点审批
    static let protectedSecrets = [".vela/remote-token"]

    /// SBPL:允许一切,只对敏感路径封写(`file-write*`:新建、追加、改名、删除都算写)。
    /// 三条本机实测才知道的规则:
    /// - 路径必须用内核看到的真实路径匹配:/var/… 要写成 /private/var/… 才拦得住;
    ///   URL 的 resolvingSymlinksInPath 会把 /private 前缀剥回去(本机实测),所以用 realpath(3);
    /// - 每条受保护路径原位置与解析后各写一条:条目本身是指向别处的符号链接时(dotfile 管理器的常见布局),
    ///   只写链接位置管不住写进目标;解析后那条管目标,原位置那条管替换 / 删除链接本身;
    /// - 家目录自身也要一条 literal:整个家目录改名往返(`mv ~ ~x` 再改回来)能绕开全部封写,
    ///   literal 管住家目录自身的改名 / 删除 / 改权限 / 扩展属性,家目录里面的正常写不受影响。
    static func profile(home: URL) -> String {
        let raw = home.path
        let root = canonicalPath(of: raw)
        var lines: [String] = [literalLine(root)]
        if raw != root { lines.append(literalLine(raw)) }
        for name in protectedContainers {
            lines.append(contentsOf: entryLines("literal", root + "/" + name))
        }
        for name in protectedDirectories {
            lines.append(contentsOf: entryLines("subpath", root + "/" + name))
        }
        for name in protectedFiles {
            lines.append(contentsOf: entryLines("literal", root + "/" + name))
        }
        let indented = { (rows: [String]) in rows.map { "  " + $0 }.joined(separator: "\n") }
        let unreadable = protectedSecrets.flatMap { entryLines("literal", root + "/" + $0) }
        return """
        (version 1)
        (allow default)
        (deny file-write*
        \(indented(lines)))
        (deny file-read*
        \(indented(unreadable)))
        """
    }

    /// 一条受保护路径写两条:拼出来的位置一条,解析后的真实路径一条(相同就只写一条)。
    /// 拼出来的那条管「这个位置本身」的写(删链接、换链接),解析后的那条管写进链接的目标
    private static func entryLines(_ kind: String, _ path: String) -> [String] {
        let resolved = canonicalPath(of: path)
        let line = { (p: String) in "(\(kind) \"\(escaped(p))\")" }
        return resolved == path ? [line(path)] : [line(path), line(resolved)]
    }

    private static func literalLine(_ path: String) -> String {
        "(literal \"\(escaped(path))\")"
    }

    /// SBPL 字面量转义:反斜杠与双引号都是转义字符(C 风格),不转义会把路径读歪(本机实测)
    static func escaped(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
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
