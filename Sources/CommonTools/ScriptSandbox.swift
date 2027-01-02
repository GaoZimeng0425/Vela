import AgentCore
import Foundation
import ProcessRunner
import Synchronization

/// 沙箱按哪一套规则
public enum SandboxPolicy: Sendable {
    /// agent 写的命令(run_script):默认哪儿都不许写,只放开目录表
    case agent
    /// 用户自己写在 hooks.json 里的命令:只封敏感路径的写,其余照旧
    case userCommands
}

/// 跑脚本子进程的 Seatbelt 沙箱(ADR-0025 第 6 节),照 DSH 的三行:全允许 → 全禁写 → 放开目录表;
/// 其后是永远不许写的,与几条堵「交给别的进程去写」的拦截。目录表在 `SandboxFolders`。
///
/// 怎么套:`sandbox-exec -p <profile> <shell> -l -c <命令>`——命令照旧作为单独一个 argv 元素交给
/// SystemProcess,不拼进任何字符串。profile 每条命令现拼,后写的规则盖过先写的。
///
/// 套不上(sandbox-exec 不在 / 自检不过)就不执行,经 `announce` 报一次。
/// 逃生口:环境变量 `VELA_SCRIPT_SANDBOX=0` 显式关掉(调试用;每个实例每次用时现读,这个决定不进共享表)。
/// 弃用提示:本机(macOS 27.2)sandbox-exec 对 `-p` 不往 stderr 打任何弃用行,回读输出不用剥。
final class ScriptSandbox: @unchecked Sendable {
    /// 自检用的命令:这份 profile 起得来它(退出 0)才算套上
    private static let defaultCheckCommand = "/usr/bin/true"

    /// 自检结论:套得上,或套不上(`reason` 是为什么)
    private enum Plan {
        case enabled
        case broken(reason: String)
    }

    private let executable: String
    private let checkCommand: String
    private let environment: [String: String]
    private let policy: SandboxPolicy
    private let folders: SandboxFolders
    private let announce: (@Sendable (String) -> Void)?
    /// 「始终允许」过的目录,每条命令现读
    private let granted: @Sendable () -> [String]

    // MARK: 全进程共享的自检结果

    /// 自检与回报按进程只做一次(装配里后台命令的登记处每轮运行新建一份 runner,沙箱跟着新建;
    /// 不共享的话每轮任务多起一个自检探针、多报一次,只靠浮窗那头的节流压着)。
    /// 键是沙箱配置(executable + 自检命令 + profile),配置相同才共享——测试里各家目录各一份,互不串。
    private static let sharedPlans = Mutex<[String: Plan]>([:])
    private static let reportedKeys = Mutex<Set<String>>([])

    /// 自检用的那份:不带任何一条命令的放开项
    private var checkProfile: String { profile(for: "", granted: [], writeFolders: []) }

    private var cacheKey: String { "\(executable)|\(checkCommand)|\(checkProfile)" }

    init(
        executable: String = "/usr/bin/sandbox-exec",
        check: String = ScriptSandbox.defaultCheckCommand,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        temporary: [String] = SandboxFolders.systemTemporary,
        policy: SandboxPolicy = .agent,
        announce: (@Sendable (String) -> Void)? = nil,
        granted: @escaping @Sendable () -> [String] = { [] }
    ) {
        self.executable = executable
        self.checkCommand = check
        self.environment = environment
        self.folders = SandboxFolders(home: home, temporary: temporary)
        self.policy = policy
        self.announce = announce
        self.granted = granted
    }

    /// 这条命令的启动目标(sandbox-exec 的 argv;显式关掉的是 shell 本身)。套不上就抛,命令不执行。
    /// 自检(一份 profile 跑一条 /usr/bin/true)按进程只做一次,之后各实例直接读结果;
    /// 并发首跑最多把自检做两遍,结果一致,回报仍只出一次。
    /// 自检途中任务被取消就抛 `CancellationError`:没有结论,不记进共享表,下一条命令重新自检。
    func launch(
        of shell: String, command: String, writeFolders: [String] = []
    ) async throws -> (executable: String, arguments: [String]) {
        // 用户自己写的挂钩不跟着权限档变
        let readOnly = ReadOnlyRun.isOn && policy == .agent
        // 逃生口每个实例自己现读,在查共享表之前就短路,不把自己的「关」留给别人
        if environment["VELA_SCRIPT_SANDBOX"] == "0" {
            if readOnly { throw ProcessRunError.launchFailed("只读规划档不能关沙箱跑,命令没有执行") }
            return (shell, ["-l", "-c", command])
        }
        if case .broken(let reason) = try await sharedPlan() {
            throw ProcessRunError.launchFailed("沙箱套不上(\(reason)),命令没有执行")
        }
        let rules = readOnly ? Self.readOnlyProfile(home: folders.home)
            : profile(for: command, granted: granted(), writeFolders: writeFolders)
        return (executable, ["-p", rules, shell, "-l", "-c", command])
    }

    private func sharedPlan() async throws -> Plan {
        let key = cacheKey
        if let cached = Self.sharedPlans.withLock({ $0[key] }) { return cached }
        let plan = try await decide()
        Self.sharedPlans.withLock { $0[key] = plan }
        // 套不上的报一次(全进程、按配置键)
        if case .broken(let reason) = plan, Self.reportedKeys.withLock({ $0.insert(key).inserted }) {
            announce?("跑脚本的沙箱套不上(\(reason)),命令不执行;调试可用 VELA_SCRIPT_SANDBOX=0 显式关掉")
        }
        return plan
    }

    private func decide() async throws -> Plan {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return .broken(reason: "没找到 \(executable)")
        }
        do {
            let probe = try SystemProcess(executable: executable, arguments: ["-p", checkProfile, checkCommand], mergeOutput: true)
            let output = try await probe.output(within: .seconds(10))
            guard output.exitCode == 0 else {
                return .broken(reason: "自检没过(\(checkCommand) 退出 \(output.exitCode))")
            }
        } catch let cancelled as CancellationError {
            // 是这条命令不跑了,不是沙箱起不来:记进共享表会让之后的命令都跑不了
            throw cancelled
        } catch {
            return .broken(reason: "自检起不来:\(error.localizedDescription)")
        }
        return .enabled
    }

    private func profile(for command: String, granted: [String], writeFolders: [String]) -> String {
        switch policy {
        case .userCommands: Self.profile(home: URL(fileURLWithPath: folders.home))
        case .agent: Self.agentProfile(folders, command: command, granted: granted, requested: writeFolders)
        }
    }

    // MARK: - agent 的命令

    /// 次序固定:后写的盖过前面的
    static func agentProfile(
        _ folders: SandboxFolders, command: String, granted: [String], requested: [String]
    ) -> String {
        let home = folders.home
        let lifts = SandboxHandoff.found(in: command).lifts
        // 放行的目录按卡上那个字面路径拼,不再解析一次:放行之后换成链接也指不到别处
        let added = granted + requested
        let writable = folders.open.flatMap { entryLines("subpath", $0) } + added.map { line("subpath", $0) }
        let closed = folders.never(except: requested)
        // 每一层上级目录(连同路上的链接)改不了名,否则挪走上级就绕开了按路径认的规则;
        // 放开的目录自身也不许挪走或换成链接:换了,下一条命令解析到的就是别处
        let parents = folders.never().flatMap { WriteSandbox.steps(to: ($0 as NSString).deletingLastPathComponent) }
        // Vela 的那三样除外:原子写就是「写临时文件再改名盖上去」
        let kept = added.filter { path in !SandboxFolders.grantable.contains { path == home + "/" + $0 } }
        let pinned = Set(parents + folders.open + kept).sorted().map { line("literal", $0) }
        var apps = ["file-mount", "job-creation"]
        if !lifts.contains(.apps) { apps.append("appleevent-send") }
        if !lifts.contains(.apps), !lifts.contains(.web) { apps.append("lsopen") }
        let ownDomains = #"(preference-domain "com.gaozimeng.vela" "kCFPreferencesAnyApplication" ".GlobalPreferences")"#
        var sockets: [String] = []
        if !lifts.contains(.docker) { sockets.append(#"(remote unix-socket (path-regex #"/(docker|podman)[^/]*\.sock$"))"#) }
        if !lifts.contains(.tmux) { sockets.append(#"(remote unix-socket (path-regex #"^/private/tmp/tmux-[0-9]+/"))"#) }
        if !lifts.contains(.herdr) {
            sockets += [".config/herdr", ".config/herdr-app", ".local/state/herdr-core"]
                .map { "(remote unix-socket (subpath \"\(escaped(home + "/" + $0))\"))" }
        }
        let rules = [
            "(version 1)",
            "(allow default)",
            #"(allow process-exec* (literal "/bin/ps") (with no-sandbox))"#,
            "(deny file-write*)",
            "(allow file-write* \((devices + writable).joined(separator: " ")))",
            "(deny file-write* \(closedLines(closed).joined(separator: " ")))",
            "(deny file-read* \(secretLines(home).joined(separator: " ")))",
            "(deny \(apps.joined(separator: " ")))",
            lifts.contains(.preferences) ? "(deny user-preference-write \(ownDomains))" : "(deny user-preference-write)",
            sockets.isEmpty ? "" : "(deny network-outbound \(sockets.joined(separator: " ")))",
            "(deny file-write-unlink \(pinned.joined(separator: " ")))",
            // tmux 的套接字在放开的临时目录里:删掉它,下一个 tmux 服务起在哪就由这条命令说了算
            lifts.contains(.tmux) ? "" : ##"(deny file-write-unlink (regex #"^/private/tmp/tmux-[0-9]+(/|$)"))"##,
            "(deny file-write-create (require-all (vnode-type SYMLINK) (require-any \(pinned.joined(separator: " ")))))",
            "(deny system-fcntl (fcntl-command 80 110))",
        ]
        return rules.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// 怎么样都放开写的那几个设备节点
    private static let devices = ["null", "zero", "tty", "ptmx", "stdout", "stderr", "dtracehelper"]
        .map { "(literal \"/dev/\($0)\")" } + [##"(regex #"^/dev/ttys[0-9]+")"##, #"(subpath "/dev/fd")"#]

    /// 只读规划档那一份:照 DSH 的 read-only(全允许 → 全禁写,只留设备节点),另外堵住不写文件也能改东西的几条路——
    /// 联网(推送、发请求、docker 与 tmux 的套接字)、指挥别的程序、剪贴板、偏好、给别的进程发信号
    static func readOnlyProfile(home: String) -> String {
        [
            "(version 1)",
            "(allow default)",
            #"(allow process-exec* (literal "/bin/ps") (with no-sandbox))"#,
            "(deny file-write*)",
            "(allow file-write* \(devices.joined(separator: " ")))",
            "(deny file-read* \(secretLines(home).joined(separator: " ")))",
            "(deny network*)",
            "(deny appleevent-send lsopen file-mount job-creation user-preference-write)",
            #"(deny mach-lookup (global-name "com.apple.pasteboard.1"))"#,
            "(deny signal)",
            "(allow signal (target same-sandbox))",
            "(deny system-fcntl (fcntl-command 80 110))",
        ].joined(separator: "\n")
    }

    private static func closedLines(_ paths: [String]) -> [String] {
        paths.flatMap { entryLines("subpath", $0) }
    }

    private static func secretLines(_ root: String) -> [String] {
        protectedSecrets.flatMap { entryLines("literal", root + "/" + $0) }
    }

    // MARK: - profile

    /// 只封自身(改名、删除),里面照常写:把上层目录改个名就绕开了里面那几个文件的封写与封读
    static let protectedContainers = ["Library", "Library/Preferences", ".vela"]

    /// 连读都封的:手机遥控的令牌,读到就能替用户点审批
    static let protectedSecrets = [".vela/remote-token"]

    /// 用户自己写的命令(挂钩)与插件用的那份。SBPL:允许一切,只对敏感路径封写(`file-write*`:新建、追加、改名、删除都算写)。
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
        var lines: [String] = [line("literal", root)]
        if raw != root { lines.append(line("literal", raw)) }
        for name in protectedContainers {
            lines.append(contentsOf: entryLines("literal", root + "/" + name))
        }
        for name in SandboxFolders.protectedDirectories {
            lines.append(contentsOf: entryLines("subpath", root + "/" + name))
        }
        for name in SandboxFolders.protectedFiles {
            lines.append(contentsOf: entryLines("literal", root + "/" + name))
        }
        let indented = { (rows: [String]) in rows.map { "  " + $0 }.joined(separator: "\n") }
        let unreadable = secretLines(root)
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
        return resolved == path ? [line(kind, path)] : [line(kind, path), line(kind, resolved)]
    }

    private static func line(_ kind: String, _ path: String) -> String {
        "(\(kind) \"\(escaped(path))\")"
    }

    /// SBPL 字面量转义:反斜杠与双引号都是转义字符(C 风格),不转义会把路径读歪(本机实测)
    static func escaped(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func canonicalPath(of path: String) -> String { SandboxFolders.canonicalPath(of: path) }
}
