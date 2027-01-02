import AgentCore
import Foundation
import ProcessRunner

/// 在用户 shell 里跑一条命令的结果:退出码 + 合并后的输出(stdout / stderr 按写入顺序)。
public struct ScriptResult: Sendable, Equatable {
    public let exitCode: Int32
    public let output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

/// 跑 shell 命令的能力(工单 12;照 ShortcutsRunning 的模式)。
/// 超时 → 抛 `ProcessRunError.timedOut`(子进程已终止);会话取消 → 抛 `CancellationError`(同样终止)。
public protocol ScriptRunning: Sendable {
    func run(command: String, timeout: Duration) async throws -> ScriptResult
    /// `writeFolders`:这条命令另外放开写的目录(经放行的)
    func run(command: String, writeFolders: [String], timeout: Duration) async throws -> ScriptResult
}

extension ScriptRunning {
    /// 不套沙箱的实现用不上这张表:丢掉只会少放开
    public func run(command: String, writeFolders: [String], timeout: Duration) async throws -> ScriptResult {
        try await run(command: command, timeout: timeout)
    }
}

/// 真实现:用户的登录 shell(`$SHELL -l -c`,拿到 Homebrew 等 PATH),工作目录 = 主目录。
/// 子进程套 Seatbelt 沙箱(`ScriptSandbox`,ADR-0025 第 6 节);套不上不执行(经 `announce` 报一次)。前台 run_script、放后台的命令(ScriptJobs)、
/// 跑命令的挂钩都从这一个口子起子进程,沙箱只在这里套。
public struct ShellScriptRunner: ScriptRunning {
    /// 拿不到 `$SHELL` 时用的 shell(macOS 默认)
    public static let fallbackShell = "/bin/zsh"

    private let shell: String
    private let home: URL
    private let sandbox: ScriptSandbox
    private let roster: ProcessRoster

    /// 各处装配(run_script、放后台的命令、跑命令的挂钩)各建各的 runner,名册共用这一份:退出时一次收完
    private static let sharedRoster = ProcessRoster()

    public init(
        shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? ShellScriptRunner.fallbackShell,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        policy: SandboxPolicy = .agent,
        announce: (@Sendable (String) -> Void)? = nil,
        granted: @escaping @Sendable () -> [String] = { [] }
    ) {
        self.shell = shell
        self.home = home
        self.sandbox = ScriptSandbox(home: home, policy: policy, announce: announce, granted: granted)
        self.roster = Self.sharedRoster
    }

    /// 测试用:注入一份现成的沙箱(环境变量、自检命令、回报都可换)与名册(收尾是一次性的,不能拿共用的那份试)
    init(shell: String, home: URL, sandbox: ScriptSandbox, roster: ProcessRoster = ShellScriptRunner.sharedRoster) {
        self.shell = shell
        self.home = home
        self.sandbox = sandbox
        self.roster = roster
    }

    /// 应用退出前调:还在跑的命令连同子进程一起终止(先 SIGTERM,`grace` 后还在的强杀),走干净才返回;
    /// 没有在跑的立刻返回。之后再起的命令起不来。跑完了的命令留下的 `nohup … &` 服务不碰(ADR-0039)
    public static func stopForExit(grace: Duration = .seconds(1)) {
        sharedRoster.terminateAll(grace: grace)
    }

    public func run(command: String, timeout: Duration) async throws -> ScriptResult {
        try await run(command: command, environment: [:], timeout: timeout)
    }

    public func run(command: String, writeFolders: [String], timeout: Duration) async throws -> ScriptResult {
        try await run(command: command, environment: [:], writeFolders: writeFolders, timeout: timeout)
    }

    /// `environment`:只给这一条命令的环境变量(密钥走这里,不写进命令行)
    public func run(command: String, environment: [String: String], writeFolders: [String] = [],
                    timeout: Duration) async throws -> ScriptResult {
        let target = try await sandbox.launch(of: shell, command: command, writeFolders: writeFolders)
        let output = try await roster.output(within: timeout) {
            try SystemProcess(
                executable: target.executable, arguments: target.arguments, currentDirectory: home,
                environment: environment, mergeOutput: true)
        }
        return ScriptResult(exitCode: output.exitCode, output: output.stdout)
    }
}

/// run_script:在用户 shell 里执行命令,回读输出尾部 + 退出码。执行前要用户同意
/// (ScriptRule:按风险归类记);可打断:会话取消即终止子进程。
/// 命令跑完就算成功,不论退出码(grep 没匹配退出 1 也是有效结论,由大脑读退出码判断);
/// 失败只指没跑完:超时、shell 起不来、被打断。
/// `background`:放后台跑到完为止(没有 120 秒上限),立刻返回任务号,取结果用 `WaitScriptTool`,
/// 半路停掉用 `StopScriptTool`;后台命令按运行隔离(`BackgroundScripts`),这次运行结束就终止——前台命令的上限不动。
public struct RunScriptTool: AgentTool {
    public let name = "run_script"
    public let description = "在用户的 shell 里执行一条命令(工作目录为主目录),回读输出末尾与退出码;删除、推送、外传、交给别的程序等要用户同意。命令跑在沙箱里:只写得进临时目录、工具缓存与 ~/.vela,写别处要用 write_folders 申请;改 ~/.vela 里的 mcp.json、hooks.json、plugins 要把那一项本身写进 write_folders;读不到 Vela 的访问令牌,~/.ssh、shell 启动文件等申请了也改不了;swift build / swift test 要带 --disable-sandbox。~/.vela 是 Vela 自己的配置,用户要改就直接改,不用绕道终端:接 MCP server 是往 mcp.json 的 servers 里加一项(name,加 command、args、env 或 url、headers;文件权限保持 600),再把名字加进要用它的 agent 的 agents/<名字>.json(主 Agent 是 main.json)的 mcp 数组,存好自动生效,下一件任务能用。要打开应用或网页、用 docker / tmux / hc,直接写在命令里,写在脚本文件里会被拦。切分支用 git switch(git checkout 会每次都问)。适合查文件、跑 git / 构建 / 脚本。要跑超过两分钟的命令(统计大目录、构建、下载)用 background 放后台,再用 wait_script 取结果,不用再跑了用 stop_script 停掉。"
    public let parameters = [
        // 标成必填,模型才每次都写;真漏写了也照常执行(execute 不看它),界面改写命令本身
        ToolParam(type: "string", name: ToolActivity.descriptionKey,
                  description: "必填。给用户看的一句话:这条命令在做什么、为了什么。说人话,用中文,十来个字;"
                      + "不复述命令、参数、路径。好:「列出桌面上的截图」「看看有没有没提交的改动」;不好:「运行 git status -s」「执行命令」"),
        ToolParam(type: "string", name: "command", description: "完整的 shell 命令,如 git -C ~/code/vela status;"
            + "最长 \(ScriptCommand.maxCharacters) 字、\(ScriptCommand.maxLines) 行,更长的写进脚本文件再跑。"
            + #"路径、文件名用单引号包(开头的 ~/ 留在引号外,不然不展开),里面的单引号写成 '\''"#),
        ToolParam(type: "number", name: "timeout_seconds", description: "超时秒数,默认 30,最多 120(只管前台;放后台的命令没有上限,写了也不算)", required: false),
        ToolParam(type: "boolean", name: "background",
                  description: "true = 放后台:立刻返回任务号,命令接着跑(活到这次任务结束),之后用 wait_script 按任务号取结果,不用再跑了用 stop_script 停掉。要留一个一直跑的服务(如开发服务器)不要用它,照旧 nohup … &",
                  required: false),
        ToolParam(type: "string", name: "write_folders", description: "只在命令被沙箱拦了之后重提时填:要写的目录,每行一个,绝对路径或 ~ 开头;会问用户",
                  required: false),
    ]
    public let interruptible = true

    static let defaultTimeoutSeconds = 30.0
    static let timeoutRange = 1.0...120.0
    /// 回读输出的上限(字符,取尾部)
    static let outputTailLimit = 2_000

    private let runner: any ScriptRunning
    /// 会操作界面的脚本(`ScriptCommand.needsForeground`)只能在前台做:先切到目标应用(审批卡上写明了);
    /// 只问应用要数据的脚本与普通命令不切
    private let foreground: ForegroundGuard

    public init(runner: any ScriptRunning = ShellScriptRunner(), foreground: ForegroundGuard = .inactive) {
        self.runner = runner
        self.foreground = foreground
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let command = ScriptCommand.text(of: call) else {
            return .failure("run_script 缺少命令")
        }
        if ScriptCommand.usesForeground(command), let refusal = await foreground.prepare() { return refusal }
        let folders = SandboxFolders().requested(in: call)
        if call.bool("background") == true { return await startInBackground(command, folders) }
        let requested = call.number("timeout_seconds") ?? Self.defaultTimeoutSeconds
        let seconds = min(max(requested, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound)
        do {
            let result = try await runner.run(command: command, writeFolders: folders, timeout: .seconds(seconds))
            // 退出码 + 输出即证据 → confirmed
            return ToolResult(effect: .confirmed, detail: Self.report(exitCode: result.exitCode, output: result.output))
        } catch ProcessRunError.timedOut {
            // 命令跑了一段才被杀:可能已做事 → uncertain(照旧报失败);顺带告诉模型长命令的出路
            return ToolResult(ok: false, detail: "超时:\(Int(seconds))s 内没结束,已终止。要跑更久的命令用 background 放后台,再用 wait_script 取结果",
                              effect: .uncertain)
        } catch ProcessRunError.launchFailed(let reason) {
            return ToolResult(effect: .rejected, detail: "启动 shell 失败:\(reason)")
        } catch is CancellationError {
            // 打断前命令在跑:效果未知 → uncertain(照旧报失败)
            return ToolResult(ok: false, detail: "已被打断,命令已终止", effect: .uncertain)
        } catch {
            return ToolResult(effect: .rejected, detail: "执行失败:\(error.localizedDescription)")
        }
    }

    /// 放后台:交给这次运行的后台命令登记处,立刻返回任务号。这次运行没有登记处的(不包后台命令的运行)放不了
    private func startInBackground(_ command: String, _ folders: [String]) async -> ToolResult {
        guard let scripts = BackgroundScripts.current else {
            // 没投递、可换法(前台跑或拆小)→ rejected
            return ToolResult(effect: .rejected, detail: "这次任务放不了后台命令:改用 timeout_seconds(最多 120 秒),或把命令拆小")
        }
        let job = await scripts.start(command, writeFolders: folders)
        return ToolResult(effect: .confirmed, detail: "已在后台开始:\(job)。用 wait_script 等它跑完(每次最多等 600 秒,没完再等),"
            + "不用再跑了用 stop_script 停掉;这次任务结束时它会被终止")
    }

    /// 会不会对前台界面动手:认法在 `ScriptCommand.drivesUI`(一步多调用的规则也用它)
    static func drivesUI(_ command: String) -> Bool { ScriptCommand.drivesUI(command) }

    /// 跑完了的命令回给模型的写法:退出码、输出末尾、可能是沙箱拦的提示。前台、wait_script、stop_script 都用它
    static func report(exitCode: Int32, output: String) -> String {
        "\(ScriptExit.line(exitCode))\n\(tail(of: output))\(sandboxHintIfLikely(exitCode: exitCode, output: output))"
    }

    /// 只回读尾部(报错和结论通常在最后),注明前面省略了多少。
    static func tail(of output: String) -> String {
        guard !output.isEmpty else { return "(无输出)" }
        guard output.count > outputTailLimit else { return output }
        return "…(前略 \(output.count - outputTailLimit) 字)\n" + output.suffix(outputTailLimit)
    }

    /// 便宜的区别(不求精确):命令退出码非零、输出里有 operation not permitted,提示可能是沙箱拦的。
    /// 大小写不敏感地找:zsh 对重定向报小写,外层命令报首字母大写。前台与后台(wait_script)的结果都用它
    static func sandboxHintIfLikely(exitCode: Int32, output: String) -> String {
        guard exitCode != 0,
              output.range(of: "operation not permitted", options: .caseInsensitive) != nil else { return "" }
        if ReadOnlyRun.isOn {
            return "\n(注:现在是只读规划档,沙箱里写不了文件、连不了网;别重试,也别填 write_folders)"
        }
        return "\n(注:输出里有 operation not permitted,可能是沙箱拦的:圈外的目录默认不许写。确实要写的,把目录写进 write_folders"
            + "(每行一个,绝对路径或 ~ 开头)、原样重提一次,会问用户;被拒了就停下来说明,别绕道终端或别的应用。"
            + "~/.ssh、shell 启动文件等申请了也写不进;改 ~/.vela 里的 mcp.json、hooks.json、plugins 要把那一项本身写进 write_folders,申请 ~/.vela 没用)"
    }
}

/// wait_script:等一条放后台的命令(run_script 的 `background`)跑完,取退出码与输出末尾。只等不执行,不过门控;
/// 等到上限还没完就先回来(命令不被终止,可以再等)。可打断:运行被停止立即返回。
/// 反复调同一个任务号是常态:不算「同参数重复」(`SpinDetection.pollingTools`)
public struct WaitScriptTool: AgentTool {
    public let name = "wait_script"
    public let description = "等一条放后台的命令(run_script 的 background)跑完,取它的退出码与输出末尾;最多等 timeout_seconds,没跑完就先回来(命令不被终止,可以再等一次)。"
    public let parameters = [
        ToolParam(type: "string", name: "job", description: "后台命令的任务号,照 run_script 放后台时返回的写(如 job-1)"),
        ToolParam(type: "number", name: "timeout_seconds", description: "最多等多少秒,默认 600,最多 600", required: false),
    ]
    public let interruptible = true
    public let needsFreshObservation = false
    public let runsConcurrently = true

    /// 单次等待的上限:比前台命令的 120 秒长——等的是一个已知在跑的任务,停止按钮照旧立刻生效
    static let defaultTimeoutSeconds = 600.0
    static let timeoutRange = 1.0...600.0

    public init() {}

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let job = BackgroundJobReply.job(in: call) else { return .failure("wait_script 缺少任务号") }
        guard let scripts = BackgroundScripts.current else {
            return ToolResult(effect: .rejected, detail: "这次任务没有放后台的命令:先用 run_script 带 background 放一条")
        }
        let requested = call.number("timeout_seconds") ?? Self.defaultTimeoutSeconds
        let seconds = min(max(requested, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound)
        switch await scripts.wait(job, for: .seconds(seconds)) {
        case .finished(let exitCode, let output):
            return ToolResult(effect: .confirmed, detail: RunScriptTool.report(exitCode: exitCode, output: output))
        case .failed(let reason):
            return BackgroundJobReply.broken(reason)
        case .stopped(let after):
            return BackgroundJobReply.broken("\(job) 是你用 stop_script 停掉的(当时跑了 \(BackgroundJobReply.spelled(after))):"
                + "没有退出码和输出可取,它做到哪一步说不准")
        case .stillRunning:
            // 运行被停止时等待也提前回来:如实说被打断,不说「已等了多久」
            if Task.isCancelled { return .failure("等待被打断") }
            return .success("还没跑完(已等 \(Int(seconds)) 秒)。再等一次,或先做别的、之后再来取")
        case .unknown:
            return BackgroundJobReply.unknown(job)
        }
    }
}
