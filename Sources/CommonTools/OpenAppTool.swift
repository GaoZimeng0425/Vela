import AgentCore
import AppKit
import Foundation
import ProcessRunner

/// open_app:按名字(英文名/中文名/mdfind 兜底)打开应用。
public struct OpenAppTool: AgentTool {
    public let name = "open_app"
    public let description = "打开 macOS 应用(支持中文名/英文名)。默认在后台打开,不抢用户的前台;会等应用就绪再返回,打开后可直接操作"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "应用名,如 微信/Safari/备忘录"),
        ToolParam(type: "boolean", name: "show",
                  description: "true=带到前面(只在用户明说要看到、要切到它时传;动过手之后再传要用户同意,他不让用前台时就在后台打开);false=在后台打开"),
    ]

    /// 票 D4:启动就绪结果。ready = isFinishedLaunching 且过了宽限;stillLaunching = 等满
    /// 预算还没就绪(慢启动/首启动配目录);nil(识别不出目标)= 不等待(旧行为)。
    public enum Readiness: Sendable, Equatable { case ready, stillLaunching }

    /// 就绪等待(注入点;默认 waitForReadiness)
    private let readiness: @Sendable (String, String?) async -> Readiness?
    /// 启动结果:找不到应用,或已打开(能定位到 .app 路径时带回,据它取 bundleID)
    public enum Launch: Sendable, Equatable { case notFound, opened(appPath: String?) }

    /// 启动动作(注入点;默认 open -a 阶梯;第二个参数 = 带不带到前面)——测试不真启应用
    private let launch: @Sendable (String, Bool) async -> Launch
    /// 起子进程的工厂(注入点;默认 SystemProcess):测试换成会卡住的真进程(/bin/sleep),
    /// 不真启应用也能测「到上限就返回」。只服务本类型的三处子进程调用(open -a / open <路径> / mdfind)
    typealias SpawnProcess = @Sendable (String, [String]) throws -> any RunningProcess
    /// 默认起法:stdout / stderr 分两路管道(SystemProcess 并发读,写满不会互相等死)
    static let systemSpawn: SpawnProcess = { try SystemProcess(executable: $0, arguments: $1) }
    /// 子进程等待上限:open 平时亚秒返回,mdfind 是索引查询(亚秒到秒级),10 秒给慢机器留足余量;
    /// 上限的意义是防挂死占住会话线程,不是精确计时,再宽只是拖长最坏路径的反馈
    static let subprocessTimeout: Duration = .seconds(10)
    /// 状态块回执(状态块 v1):打开过的应用名进 <vela:ctx>
    private let context: ContextState?
    /// 打开的应用是哪个进程(注入点;默认按 bundleID / 名字查运行中的应用)——记成这件任务的目标
    private let runningApp: @Sendable (String, String?) async -> TaskTarget.App?
    /// 此刻的前台应用(不是 Vela 自己才算;注入点):launch 前记一次,查不到进程时只认换上来的新前台
    private let frontmostApp: @Sendable () async -> TaskTarget.App?

    /// 带到前面之前等用户停手(注入点;默认与前台动作同一个等法);到上限还在操作返回 false
    private let awaitIdleInput: @Sendable () async -> Bool

    /// 带到前面过的应用(全机一份,与门控拿同一个)
    private let shown: ShownMark

    public init(
        readiness: (@Sendable (String, String?) async -> Readiness?)? = nil,
        launch: (@Sendable (String, Bool) async -> Launch)? = nil,
        context: ContextState? = nil,
        runningApp: (@Sendable (String, String?) async -> TaskTarget.App?)? = nil,
        frontmostApp: (@Sendable () async -> TaskTarget.App?)? = nil,
        awaitIdleInput: (@Sendable () async -> Bool)? = nil,
        shown: ShownMark = ShownMark()
    ) {
        self.shown = shown
        self.readiness = readiness ?? Self.waitForReadiness
        self.launch = launch ?? { await Self.open($0, show: $1) }
        self.context = context
        self.runningApp = runningApp ?? Self.findRunningApp
        self.frontmostApp = frontmostApp ?? Self.foreignFrontmostApp
        self.awaitIdleInput = awaitIdleInput ?? { await ForegroundGuard.awaitIdleInput(limit: ForegroundGuard.inputWaitLimit) }
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return .failure("open_app 缺少应用名")
        }
        guard !name.contains("/") else { return .failure("应用名不合法") }
        let asked = ForegroundRequest.wantsShow(call)
        // 用户还在打字点鼠标就不抢:改为后台打开,结果里说明
        var show = false
        if asked { show = await awaitIdleInput() }
        // 打开前的前台(只有带到前面且要记目标时才读):退路只认换上来的新前台。后台打开时前台是用户在用的应用,不能当目标
        let before = show ? await frontmostApp() : nil
        // 已打开 = open 命令退出码 0:进程已拉起但没核实到前台 → delivered;
        // 找不到应用 = 目标解析失败,未投递 → rejected
        guard case .opened(let appPath) = await launch(name, show) else {
            return ToolResult(effect: .rejected, detail: "找不到应用「\(name)」")
        }
        await context?.note(apps: [name]) // 回执:成功打开的应用
        // bundleID:打开时定位到的 .app 优先,否则按名字解析(解析不到不碍事,open -a 自己还认得更多名字);
        // await 进不了 ?? 的自动闭包:定位不到才走异步解析
        var bundleID = appPath.flatMap(Self.bundleID(atPath:))
        if bundleID == nil { bundleID = await Self.knownBundleID(named: name) }
        // 票 D4:open 退出码 0 ≠ 就绪——应用还在启动时下一个观察是空屏/启动画面,模型只能瞎猜。
        // 等 isFinishedLaunching + 宽限,让 open_app 之后的第一个观察就是真界面。
        let readied = await readiness(name, bundleID)
        // 打开即重新指定这件任务的目标:bundleID / 名字查运行中的进程;查不到退回打开后换上来的新前台
        // (open 会把它带到前台;与打开前同一个不算,那多半是没切过来);仍认不出:带到前面的清掉目标、下一次观察重新记,
        // 后台打开的记成目标未知(清掉的话下一次观察会记成用户在用的应用)
        // 打开的是 Vela 自己:打开可以,但不记成目标(任何动作都不许落在自己身上)
        var app: TaskTarget.App?
        if show || TaskTarget.current != nil {
            app = await runningApp(name, bundleID)
            if app == nil, show, let now = await frontmostApp(), now.pid != before?.pid { app = now }
        }
        let isSelf = app.map { OwnProcess.owns($0.pid) } ?? false
        if show { markShown(app, name: name) }
        var unrecognized = false
        if let target = TaskTarget.current {
            if isSelf {
                target.noteUnknown(name: name)
            } else if let app {
                target.note(pid: app.pid, name: app.name)
            } else if show {
                target.clear()
            } else {
                target.noteUnknown(name: name)
                unrecognized = true
            }
        }
        if unrecognized {
            return ToolResult(effect: .delivered,
                              detail: "请求打开了「\(name)」但没认出它的进程,用 list_apps 看准确名字再 open_app")
        }
        let kept = asked ? "在后台打开,没有带到前面:用户还在操作键盘鼠标,不抢焦点" : "在后台打开,没有带到前面"
        let place = show ? "已带到前面" : kept
        if isSelf {
            return ToolResult(effect: .delivered, detail: "已打开 \(name)(\(place));不能操作 Vela 自己")
        }
        let state = switch readied {
        case .ready: "已就绪,"
        case .stillLaunching: "还在启动,界面可能要再等一下,"
        case nil: ""
        }
        return ToolResult(effect: .delivered, detail: "已打开 \(name)(\(state)\(place))")
    }

    /// 真带到了前面:记一笔,之后对它动手要放行(跨链、跨轮次都算)。Vela 自己不记,本来就不让操作
    private func markShown(_ app: TaskTarget.App?, name: String) {
        guard let app else { return shown.showUnknown() }
        guard !OwnProcess.owns(app.pid) else { return }
        shown.show(pid: app.pid, name: app.name ?? name)
    }

    /// 运行中的应用:bundleID 优先,否则按显示名(不分大小写)
    @Sendable static func findRunningApp(name: String, bundleID: String?) async -> TaskTarget.App? {
        await MainActor.run {
            let byBundle = bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            let lowered = name.lowercased()
            let app = byBundle ?? NSWorkspace.shared.runningApplications.first { $0.localizedName?.lowercased() == lowered }
            return app.map { TaskTarget.App(pid: $0.processIdentifier, name: $0.localizedName ?? name) }
        }
    }

    /// 此刻的前台应用(是 Vela 自己就不算)
    @Sendable static func foreignFrontmostApp() async -> TaskTarget.App? {
        await MainActor.run {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
            return TaskTarget.App(pid: app.processIdentifier, name: app.localizedName)
        }
    }

    /// 解析名字 → bundleID(路径解析 + Spotlight 显示名;只为识别等待目标)。
    /// await 进不了 ?? 的自动闭包:目录扫描未中才走 mdfind(保持短路)
    static func knownBundleID(named name: String) async -> String? {
        var path = resolveAppPath(named: name)
        if path == nil { path = await spotlightAppPath(named: name) }
        guard let path else { return nil }
        return bundleID(atPath: path)
    }

    @Sendable static func bundleID(atPath path: String) -> String? {
        Bundle(url: URL(fileURLWithPath: path))?.bundleIdentifier
    }

    /// 默认就绪等待:先给系统一拍登记进程(200ms),轮询目标应用 isFinishedLaunching
    /// (≤5s,100ms 步),就绪后再 1.5s 宽限让首屏/窗口搭起来(agent-desktop 同款);
    /// 等满没就绪 → stillLaunching;始终认不出目标(bundleID 与名字都匹配不上)→ nil 不等。
    static func waitForReadiness(name: String, bundleID: String?) async -> Readiness? {
        let needle = name.lowercased()
        try? await Task.sleep(for: .milliseconds(200))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        // 名字匹配的兜底:1.5s 内连候选都看不到就放弃等待(别为模糊名字白挂 5s)
        let giveUpLooking = bundleID == nil ? ContinuousClock.now.advanced(by: .seconds(1.5)) : deadline
        var sawCandidate = false
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return nil } // 取消后别空转到 deadline(评审 P2-3)
            let found = await MainActor.run { () -> Bool? in
                let app = NSWorkspace.shared.runningApplications.first {
                    $0.activationPolicy == .regular && !$0.isTerminated &&
                        (bundleID != nil ? $0.bundleIdentifier == bundleID : $0.localizedName?.lowercased() == needle)
                }
                return app.map { $0.isFinishedLaunching } // nil = 没找到候选
            }
            if let found {
                sawCandidate = true
                if found {
                    try? await Task.sleep(for: .milliseconds(1500)) // 宽限:窗口搭建
                    return .ready
                }
            } else if ContinuousClock.now > giveUpLooking {
                return nil
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return sawCandidate ? .stillLaunching : nil
    }

    /// `open` 的参数:后台打开加 `-g`
    static func openArguments(_ arguments: [String], show: Bool) -> [String] { show ? arguments : ["-g"] + arguments }

    /// `open -a` → 应用目录扫描(文件名/Info.plist/lproj)→ mdfind 显示名。
    /// 三处子进程等待都有上限(output(within:)):open 平时亚秒返回,上限只在机器满载把它挂住这类
    /// 异常时兜底,防它占死一个并发线程、不响应取消(SystemProcess 到点整组 SIGTERM,1 秒后 SIGKILL)。
    /// await 进不了 ?? 的自动闭包:目录扫描未中才走 mdfind(保持短路)。
    @Sendable static func open(_ name: String, show: Bool = true, spawn: SpawnProcess = OpenAppTool.systemSpawn,
                               timeout: Duration = OpenAppTool.subprocessTimeout) async -> Launch {
        do {
            let out = try await spawn("/usr/bin/open", openArguments(["-a", name], show: show)).output(within: timeout)
            if out.exitCode == 0 { return .opened(appPath: nil) } // open -a 自己认的名字:路径交给 knownBundleID
        } catch ProcessRunError.timedOut, is CancellationError {
            // 上限到点 / 会话被打断:open -a 的请求多半已送达 LaunchServices(平时亚秒返回,
            // 卡到上限只剩系统级异常)——按已打开返回;别落回目录扫描再拉起一次,重复打开比误报「已打开」糟
            return .opened(appPath: nil)
        } catch {
            // 起不来(进程创建失败):落回目录扫描,与现状 catch 一致
        }
        var path = resolveAppPath(named: name)
        if path == nil { path = await spotlightAppPath(named: name, spawn: spawn, timeout: timeout) }
        guard let path else { return .notFound }
        return await openPath(path, show: show, spawn: spawn, timeout: timeout) ? .opened(appPath: path) : .notFound
    }

    /// `open <路径>`:把解析出的 .app 路径交给 LaunchServices。
    @Sendable static func openPath(_ path: String, show: Bool = true, spawn: SpawnProcess = OpenAppTool.systemSpawn,
                                   timeout: Duration = OpenAppTool.subprocessTimeout) async -> Bool {
        do {
            return try await spawn("/usr/bin/open", openArguments([path], show: show)).output(within: timeout).exitCode == 0
        } catch ProcessRunError.timedOut, is CancellationError {
            // 上限到点 / 会话被打断:请求多半已送达 LaunchServices,按已打开(true)返回,不重复拉起;
            // 起不来 → false(与现状 catch 一致)
            return true
        } catch {
            return false
        }
    }

    /// 应用目录扫描:文件名(去 .app)、Info.plist 显示/包名、zh lproj 中文名。
    static func resolveAppPath(
        named name: String,
        roots: [URL] = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
    ) -> String? {
        let needle = name.lowercased()
        var containsHit: (URL, Int)?
        for root in roots {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            else { continue }
            for appURL in entries where appURL.pathExtension == "app" {
                let aliases = Self.nameAliases(of: appURL)
                if aliases.contains(needle) { return appURL.path }
                if let hit = aliases.first(where: { $0.contains(needle) }) {
                    if containsHit == nil || hit.count < containsHit!.1 { containsHit = (appURL, hit.count) }
                }
            }
        }
        return containsHit?.0.path
    }

    /// 一个 app 的全部可匹配名字(全小写)。
    static func nameAliases(of appURL: URL) -> Set<String> {
        var aliases: Set<String> = [appURL.deletingPathExtension().lastPathComponent.lowercased()]
        let infoKeys = ["CFBundleDisplayName", "CFBundleName"]
        if let bundle = Bundle(url: appURL) {
            for key in infoKeys {
                if let v = bundle.object(forInfoDictionaryKey: key) as? String { aliases.insert(v.lowercased()) }
            }
            for lproj in ["zh_CN.lproj", "zh-Hans.lproj", "zh-Hans-CN.lproj"] {
                let stringsURL = appURL.appendingPathComponent("Contents/Resources/\(lproj)/InfoPlist.strings")
                guard let data = try? Data(contentsOf: stringsURL),
                      let dict = try? PropertyListSerialization.propertyList(
                          from: data, options: [], format: nil) as? [String: String]
                else { continue }
                for key in infoKeys {
                    if let v = dict[key] { aliases.insert(v.lowercased()) }
                }
            }
        }
        return aliases
    }

    /// Spotlight 显示名查询(系统 App 中文名只在这里)。mdfind 只读;输出由 SystemProcess 并发读——
    /// 旧写法 waitUntilExit 之后才 readDataToEndOfFile,输出写满 64KB 管道就互相等死(本机 427KB
    /// 输出实测挂死);上限防慢查询挂住。超时 / 被打断 / 退出码非 0 / 起不来 → nil:
    /// 查询失败只是少一条解析路径,目录扫描兜底。
    @Sendable static func spotlightAppPath(
        named name: String,
        spawn: SpawnProcess = OpenAppTool.systemSpawn,
        timeout: Duration = OpenAppTool.subprocessTimeout
    ) async -> String? {
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        let query = "kMDItemDisplayName == '\(escaped)' && kMDItemContentType == 'com.apple.application-bundle'"
        guard let out = try? await spawn("/usr/bin/mdfind", [query]).output(within: timeout),
              out.exitCode == 0 else { return nil }
        return out.stdout.split(separator: "\n").first { $0.hasSuffix(".app") }.map(String.init)
    }
}
