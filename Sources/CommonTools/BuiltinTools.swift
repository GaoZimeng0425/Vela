import AppKit
import Foundation
import AgentCore
import ProcessRunner
import ScreenContext
import ComputerUse

// MARK: - 六个工具(ADR-0011:ref 语义定位优先,坐标兜底)

/// open_app:按名字(英文名/中文名/mdfind 兜底)打开应用。
public struct OpenAppTool: AgentTool {
    public let name = "open_app"
    public let description = "打开 macOS 应用(支持中文名/英文名)。会等应用就绪再返回,打开后可直接操作"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "应用名,如 微信/Safari/备忘录"),
    ]

    /// 票 D4:启动就绪结果。ready = isFinishedLaunching 且过了宽限;stillLaunching = 等满
    /// 预算还没就绪(慢启动/首启动配目录);nil(识别不出目标)= 不等待(旧行为)。
    public enum Readiness: Sendable, Equatable { case ready, stillLaunching }

    /// 就绪等待(注入点;默认 waitForReadiness)
    private let readiness: @Sendable (String, String?) async -> Readiness?
    /// 启动结果:找不到应用,或已打开(能定位到 .app 路径时带回,据它取 bundleID)
    public enum Launch: Sendable, Equatable { case notFound, opened(appPath: String?) }

    /// 启动动作(注入点;默认 open -a 阶梯)——测试不真启应用
    private let launch: @Sendable (String) async -> Launch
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

    public init(
        readiness: (@Sendable (String, String?) async -> Readiness?)? = nil,
        launch: (@Sendable (String) async -> Launch)? = nil,
        context: ContextState? = nil,
        runningApp: (@Sendable (String, String?) async -> TaskTarget.App?)? = nil,
        frontmostApp: (@Sendable () async -> TaskTarget.App?)? = nil
    ) {
        self.readiness = readiness ?? Self.waitForReadiness
        self.launch = launch ?? { await Self.open($0) }
        self.context = context
        self.runningApp = runningApp ?? Self.findRunningApp
        self.frontmostApp = frontmostApp ?? Self.foreignFrontmostApp
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return .failure("open_app 缺少应用名")
        }
        guard !name.contains("/") else { return .failure("应用名不合法") }
        // 打开前的前台(只有要记目标时才读):退路只认换上来的新前台
        let before = TaskTarget.current == nil ? nil : await frontmostApp()
        // 已打开 = open 命令退出码 0:进程已拉起但没核实到前台 → delivered;
        // 找不到应用 = 目标解析失败,未投递 → rejected
        guard case .opened(let appPath) = await launch(name) else {
            return ToolResult(effect: .rejected, detail: "找不到应用「\(name)」")
        }
        await context?.note(apps: [name])  // 回执:成功打开的应用
        // bundleID:打开时定位到的 .app 优先,否则按名字解析(解析不到不碍事,open -a 自己还认得更多名字);
        // await 进不了 ?? 的自动闭包:定位不到才走异步解析
        var bundleID = appPath.flatMap(Self.bundleID(atPath:))
        if bundleID == nil { bundleID = await Self.knownBundleID(named: name) }
        // 票 D4:open 退出码 0 ≠ 就绪——应用还在启动时下一个观察是空屏/启动画面,模型只能瞎猜。
        // 等 isFinishedLaunching + 宽限,让 open_app 之后的第一个观察就是真界面。
        let readied = await readiness(name, bundleID)
        // 打开即重新指定这件任务的目标:bundleID / 名字查运行中的进程;查不到退回打开后换上来的新前台
        // (open 会把它带到前台;与打开前同一个不算,那多半是没切过来);仍认不出就清掉目标,下一次观察重新记
        if let target = TaskTarget.current {
            var app = await runningApp(name, bundleID)
            if app == nil, let now = await frontmostApp(), now.pid != before?.pid { app = now }
            if let app { target.note(pid: app.pid, name: app.name) } else { target.clear() }
        }
        switch readied {
        case .ready: return ToolResult(effect: .delivered, detail: "已打开 \(name)(已就绪)")
        case .stillLaunching: return ToolResult(effect: .delivered, detail: "已打开 \(name)(还在启动,界面可能要再等一下)")
        case nil: return ToolResult(effect: .delivered, detail: "已打开 \(name)")
        }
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
            if Task.isCancelled { return nil }  // 取消后别空转到 deadline(评审 P2-3)
            let found = await MainActor.run { () -> Bool? in
                let app = NSWorkspace.shared.runningApplications.first {
                    $0.activationPolicy == .regular && !$0.isTerminated &&
                        (bundleID != nil ? $0.bundleIdentifier == bundleID : $0.localizedName?.lowercased() == needle)
                }
                return app.map { $0.isFinishedLaunching }  // nil = 没找到候选
            }
            if let found {
                sawCandidate = true
                if found {
                    try? await Task.sleep(for: .milliseconds(1500))  // 宽限:窗口搭建
                    return .ready
                }
            } else if ContinuousClock.now > giveUpLooking {
                return nil
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return sawCandidate ? .stillLaunching : nil
    }

    /// `open -a` → 应用目录扫描(文件名/Info.plist/lproj)→ mdfind 显示名。
    /// 三处子进程等待都有上限(output(within:)):open 平时亚秒返回,上限只在机器满载把它挂住这类
    /// 异常时兜底,防它占死一个并发线程、不响应取消(SystemProcess 到点整组 SIGTERM,1 秒后 SIGKILL)。
    /// await 进不了 ?? 的自动闭包:目录扫描未中才走 mdfind(保持短路)。
    @Sendable static func open(_ name: String, spawn: SpawnProcess = OpenAppTool.systemSpawn, timeout: Duration = OpenAppTool.subprocessTimeout) async -> Launch {
        do {
            let out = try await spawn("/usr/bin/open", ["-a", name]).output(within: timeout)
            if out.exitCode == 0 { return .opened(appPath: nil) }  // open -a 自己认的名字:路径交给 knownBundleID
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
        return await openPath(path, spawn: spawn, timeout: timeout) ? .opened(appPath: path) : .notFound
    }

    /// `open <路径>`:把解析出的 .app 路径交给 LaunchServices。
    @Sendable static func openPath(_ path: String, spawn: SpawnProcess = OpenAppTool.systemSpawn, timeout: Duration = OpenAppTool.subprocessTimeout) async -> Bool {
        do {
            return try await spawn("/usr/bin/open", [path]).output(within: timeout).exitCode == 0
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
    @Sendable static func spotlightAppPath(named name: String, spawn: SpawnProcess = OpenAppTool.systemSpawn, timeout: Duration = OpenAppTool.subprocessTimeout) async -> String? {
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        let query = "kMDItemDisplayName == '\(escaped)' && kMDItemContentType == 'com.apple.application-bundle'"
        guard let out = try? await spawn("/usr/bin/mdfind", [query]).output(within: timeout),
              out.exitCode == 0 else { return nil }
        return out.stdout.split(separator: "\n").first { $0.hasSuffix(".app") }.map(String.init)
    }
}

/// type_text:打字。可带 ref 先把焦点移到那个输入框(AX 聚焦,不行就点它中心)。
public struct TypeTextTool: AgentTool {
    public let name = "type_text"
    public let description = "打字(插入文字)。传 ref 会先聚焦该输入框;不传则输入到当前焦点。要替换原内容先 press_key cmd+a"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "text", description: "要输入的完整文字"),
        ToolParam(type: "string", name: "ref", description: "目标输入框编号,如 e3(可省)", required: false),
    ]

    private let typing: TextTyping
    private let elements: any ElementResolving
    private let poster: EventSynthesizing
    /// 打字落在前台:前台是 Vela(对话窗口)时先切到目标应用
    private let foreground: ForegroundGuard
    /// 前台他应用 pid(注入点;默认 NSWorkspace 直读,等属主到前台用)
    private let frontmostPID: @Sendable () async -> pid_t?

    public init(typing: TextTyping, elements: any ElementResolving = EmptyElementTable(), poster: EventSynthesizing = CGEventPoster(),
                foreground: ForegroundGuard = .inactive, frontmostPID: (@Sendable () async -> pid_t?)? = nil) {
        self.typing = typing
        self.elements = elements
        self.poster = poster
        self.foreground = foreground
        self.frontmostPID = frontmostPID ?? ClickTool.frontmostForeignPID
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let text = call.string("text"), !text.isEmpty else {
            return .failure("type_text 缺少文字")
        }
        guard text.count <= 3000 else { return .failure("文字太长(\(text.count) 字,上限 3000)") }
        if let ref = nonEmpty(call.string("ref")) {
            guard let handle = elements.element(for: ref) else { return staleRef(ref) }
            // 前台不是输入框的属主就先切过来:AX 聚焦不激活应用,不切的话下面等属主到前台必然落空
            if let refusal = await foreground.prepare(owner: handle.ownerPID) { return refusal }
            if !handle.focus() {
                guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
                guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
                _ = await poster.click(x: frame.midX, y: frame.midY, button: "left", clickCount: 1)
            }
            // 票 D2(actionability 轮询代替固定睡):AX 聚焦对**后台窗口**的元素也报成功,
            // 但打字进的是前台应用——轮询等属主真到前台(≤1s,50ms 步)再注入。
            // 等不到也照打(打进当时的前台,属主没激活时可能打错地方——下一轮观察兜底;
            // 注入通道的前台校验只认它捕获时的前台,不校验属主,别指望它兜这层)。属主未知保留 80ms 宽限。
            if let pid = handle.ownerPID {
                await Self.awaitFrontmost(pid: pid, timeout: .milliseconds(1000), frontmost: frontmostPID)
            } else {
                try? await Task.sleep(for: .milliseconds(80))
            }
        } else if let refusal = await foreground.prepare() {
            return refusal  // 不带 ref 打进当前焦点:前台不是动作目标时先切过去
        }
        return await typing.type(text)
    }

    /// 轮询等 pid 成为前台他应用(50ms 步);到点/取消即返回,不阻塞流水线(票 D2)。
    static func awaitFrontmost(pid: pid_t, timeout: Duration,
                               frontmost: @Sendable () async -> pid_t? = ClickTool.frontmostForeignPID) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await frontmost() == pid { return }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }  // 取消后别空转到 deadline(评审 P2-3)
        }
    }
}

/// find_control(票 D1):按文字搜可操作控件。屏幕观察每轮只装得下一部分,
/// 大窗口(Xcode/浏览器)必然截断——与其让模型看全表,不如让它「搜」;命中带稳定 [eN]
/// 编号,直接 click/type_text(ocu query 同思路,Vela 的稳定编号是额外加成)。
public struct FindControlTool: AgentTool {
    public let name = "find_control"
    public let description = "按文字找屏幕上的可操作控件(屏幕观察被截断、控件没显示全时用)。返回带 [eN] 编号的控件,直接用编号 click/type_text。按钮文字/输入框提示语/输入框里的内容都搜得到;搜不到就换关键词"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "query", description: "要找的文字,如 发送/搜索/收件人"),
    ]
    /// 不改屏幕,不必先看最新观察;但用共享的快照器,不并行——一轮只做它一个(ADR-0026 第 7 节)
    public let needsFreshObservation = false

    private let find: @Sendable (String) async -> ControlSearch
    /// 状态块回执(状态块 v1):搜到的 ref 进 <vela:ctx>,后续轮直接引用(失效会报错)
    private let context: ContextState?

    public init(find: @escaping @Sendable (String) async -> ControlSearch, context: ContextState? = nil) {
        self.find = find
        self.context = context
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let query = nonEmpty(call.string("query")) else { return .failure("find_control 缺少关键词") }
        let search = await find(query)
        await context?.note(refs: search.elements.map { hit in
            ContextState.KnownRef(ref: hit.ref,
                                   label: String(hit.label.replacingOccurrences(of: "\n", with: " ").prefix(20)),
                                   source: query)
        })
        guard !search.elements.isEmpty else {
            return .success("没搜到「\(query)」:换个关键词(按钮上的字/输入框提示),或它可能不在前台窗口(用 look 看截图确认)")
        }
        let lines = search.elements.map { hit in
            let label = hit.label.replacingOccurrences(of: "\n", with: " ")
            let value = hit.value.isEmpty ? "" : "=「\(hit.value.prefix(40).replacingOccurrences(of: "\n", with: " "))」"
            let state = (hit.focused ? "* " : "") + (hit.selected ? "✓ " : "")  // 与 [eN] 表同款:标记在编号前(评审复验 P2)
            let press = hit.pressable ? " [可press]" : ""
            return "\(state)[\(hit.ref)] \(AXSnapshot.Element.shortRole(hit.role))「\(label)」\(value)\(press)"
        }
        // 截断如实标注(评审 P1-1):收满上限/预算到点都可能还有
        let maybeMore = search.truncated ? "(可能不止这些——换更精确的关键词缩小范围)" : ""
        return .success("找到 \(search.elements.count) 个含「\(query)」的控件:\n"
            + lines.joined(separator: "\n") + maybeMore)
    }
}

/// press_key:按组合键(门控规则表盯终端 enter / ⌘Q,见 AgentCore.Gate)。
public struct PressKeyTool: AgentTool {
    public let name = "press_key"
    public let description = "按组合键/热键(修饰键+主键),如 enter、cmd+a(全选)、delete(删除选中)、cmd+c"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "key", description: "键名,如 enter/esc/tab/delete/space/a-z/0-9/f1-f5 或组合 cmd+c、cmd+q、ctrl+shift+tab"),
    ]

    private let poster: EventSynthesizing
    /// 按键发往前台:前台是 Vela(对话窗口)时先切到目标应用
    private let foreground: ForegroundGuard

    public init(poster: EventSynthesizing, foreground: ForegroundGuard = .inactive) {
        self.poster = poster
        self.foreground = foreground
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let key = nonEmpty(call.string("key")) else {
            return .failure("press_key 缺少键名")
        }
        guard KeyChord.parse(key) != nil else {
            return .failure("键名不认识:\(key)(支持字母/数字/enter/esc/tab/delete/space/方向键/F1-F5 + cmd/ctrl/alt/shift 修饰)")
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        guard !poster.secureInputActive else {
            // 票 A-3:Secure Input 期间合成键盘被系统丢弃,诚实拒绝(这类输入请用户自己来)
            return ToolResult(effect: .rejected, detail: "系统安全输入开启中(可能有密码框持有焦点),按键会被系统丢弃;这类输入请让用户自己来")
        }
        if let refusal = await foreground.prepare() { return refusal }  // 参数与权限都过了才切前台
        let ok = await poster.pressKeyChord(key)
        // CGEvent 无回执 → delivered;序列中途失败(修饰键已按下等)可能已部分上屏 → uncertain(评审 A-2 P2-2)
        return ok ? ToolResult(effect: .delivered, detail: "已按 \(key)")
                  : ToolResult(ok: false, detail: "按键发送失败:\(key)", effect: .uncertain)
    }
}

/// click:优先按 ref 语义点击(AXPress / 输入框聚焦),失败或没 ref 才落到坐标点击;
/// 坐标点击也先 hit-test,落点是能按的控件就改走 AXPress。
public struct ClickTool: AgentTool {
    public let name = "click"
    public let description = "点击界面元素。优先传 ref(屏幕观察里的 [eN] 编号);观察里没有合适元素时才用坐标 x,y(屏幕点,左上为 0,0)。坐标默认定向投递不动鼠标;网页/画布/游戏类应用定向无效或需要悬停时传 move_cursor"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "ref", description: "元素编号,如 e3(推荐)", required: false),
        ToolParam(type: "number", name: "x", description: "横坐标(点;无 ref 时用)", required: false),
        ToolParam(type: "number", name: "y", description: "纵坐标(点;无 ref 时用)", required: false),
        ToolParam(type: "string", name: "button", description: "left(默认)或 right", required: false),
        ToolParam(type: "number", name: "count", description: "1=单击(默认) 2=双击", required: false),
        ToolParam(type: "boolean", name: "move_cursor", description: "true=移动真实鼠标点击。默认定向投递不动鼠标,发给坐标所在窗口的属主应用(解析不出属主才发前台);定向对部分应用(网页/画布/游戏)也可能无效——下一轮观察确认无效再用这个", required: false),
    ]

    private let poster: EventSynthesizing
    private let elements: any ElementResolving
    /// 定向投递的目标进程(注入点;默认=动作时刻的前台他应用)
    private let frontmostPID: @Sendable () async -> pid_t?
    /// 票 C4:坐标属主(注入点;默认=最上层盖住该点的普通窗口,前台作回退)
    private let pointOwnerPID: @Sendable (CGPoint) -> pid_t?
    /// 票 C3:显示器并集(注入点;默认=活动显示器布局,越界拒收用)
    private let screens: @Sendable () -> CGRect
    /// 票 A-3:物理输入计数(注入点;默认=真人鼠标活动计数,竞争警示用)
    private let physical: @Sendable () -> Int64
    /// 坐标点击落在屏幕最上层:前台是 Vela(对话窗口可能盖住落点)时先切到目标应用
    private let foreground: ForegroundGuard

    public init(
        poster: EventSynthesizing,
        elements: any ElementResolving = EmptyElementTable(),
        frontmostPID: (@Sendable () async -> pid_t?)? = nil,
        pointOwnerPID: (@Sendable (CGPoint) -> pid_t?)? = nil,
        screens: (@Sendable () -> CGRect)? = nil,
        physical: (@Sendable () -> Int64)? = nil,
        foreground: ForegroundGuard = .inactive
    ) {
        self.foreground = foreground
        self.poster = poster
        self.elements = elements
        self.frontmostPID = frontmostPID ?? Self.frontmostForeignPID
        self.pointOwnerPID = pointOwnerPID ?? CoordinateOwnership.ownerPID(at:)
        self.screens = screens ?? ScreenGeometry.liveUnion
        self.physical = physical ?? PhysicalInput.liveCounter
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        let button = call.string("button") ?? "left"
        guard button == "left" || button == "right" else { return .failure("button 只能 left/right") }
        let count = Int(call.number("count") ?? 1)
        guard count == 1 || count == 2 else { return .failure("count 只能 1 或 2") }

        let point: CGPoint
        let target: String
        var owner: pid_t?
        if let ref = nonEmpty(call.string("ref")) {
            guard let handle = elements.element(for: ref) else { return staleRef(ref) }
            // 语义通道:左键单击优先 AXPress / 聚焦(不动鼠标,不怕坐标偏;不经前台,不切)
            if button == "left", count == 1 {
                if handle.isTextInput, handle.focus() { return ToolResult(effect: .confirmed, detail: "已聚焦 \(ref) \(handle.summary)") }
                if !handle.isTextInput {
                    switch handle.press() {
                    case .pressed:
                        return ToolResult(effect: .delivered, detail: "已点击 \(ref) \(handle.summary)")
                    case .uncertain:
                        // 绝不补坐标点击:动作可能已入队,补一次就是双击
                        return ToolResult(effect: .uncertain, detail: "已触发 \(ref) \(handle.summary)(应用响应慢,请看下一轮观察确认是否生效)")
                    case .unsupported:
                        break  // 落到坐标点击
                    }
                }
            }
            guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
            point = CGPoint(x: frame.midX, y: frame.midY)
            target = "\(ref) \(handle.summary)"
            owner = handle.ownerPID  // 退回坐标点击:切到元素属主
        } else if let x = call.number("x"), let y = call.number("y") {
            point = CGPoint(x: x, y: y)
            target = "(\(Int(x)),\(Int(y)))"
        } else {
            return .failure("click 需要 ref,或数字坐标 x/y")
        }
        // 票 C3:出了所有活动显示器的并集 = 坐标一定无效(旧布局截图的坐标/幻觉坐标),
        // 诚实拒绝而不是点到屏幕外
        let union = screens()
        if !union.isInfinite, !union.contains(point) {
            return ToolResult(effect: .rejected, detail: "坐标 \(target) 在当前所有屏幕的范围之外(可能来自显示器布局已变的旧截图)——重新 look 或换个目标")
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        // 参数与权限都过了才切前台;先切再 hit-test:对话窗口盖住落点时查不到底下的控件
        if let refusal = await foreground.prepare(owner: owner) { return refusal }
        // 落点 hit-test 命中能按的控件 → 改走 AXPress(不动鼠标,截图坐标偏几像素也点得中)。
        // 只对模型给的坐标做(ref 已试过语义通道);输入框不改道:点进输入框的位置决定光标落点,聚焦会丢掉它
        if nonEmpty(call.string("ref")) == nil, button == "left", count == 1,
           let handle = elements.element(at: point), !handle.isTextInput {
            switch handle.press() {
            case .pressed:
                return ToolResult(effect: .delivered, detail: "已点击 \(target) 处的 \(handle.summary)")
            case .uncertain:
                return ToolResult(effect: .uncertain, detail: "已触发 \(target) 处的 \(handle.summary)(应用响应慢,请看下一轮观察确认是否生效)")
            case .unsupported:
                break  // 照原坐标点
            }
        }
        // 票 A-3 点击阶梯:hit-test 改道(上方)→ 定向投递(不动鼠标)→ 物理点击(显式)。
        // 阶梯间绝不自动连发:定向投递无回执,补一次物理点击就是双击——
        // 模型看下一轮观察,必要时带着 move_cursor 重来(词表 delivered 标签即此指引)。
        // 票 C4:定向目标优先取**该点的属主**(坐标可能属于截图里非前台的可见窗口),
        // 解析不出(自家窗口盖住/浮动层)才回退前台。
        let wantPhysical = nonEmpty(call.string("move_cursor")) == "true"
        let expectedEvents = 1 + Int64(max(1, count)) * 2  // move + 每击 down/up(竞争检测扣除自报数)
        let inputBefore = physical()
        // await 不能进 ?? 的自动闭包:先取前台,再合成目标(属主优先,前台回退)
        let frontmost = await frontmostPID()
        if !wantPhysical, let pid = pointOwnerPID(point) ?? frontmost,
           await poster.targetedClick(pid: pid, x: point.x, y: point.y, button: button, clickCount: count) {
            return Self.notingPhysicalInput(
                ToolResult(effect: .delivered,
                           detail: "已\(count == 2 ? "双击" : "点击") \(target)(定向投递未动鼠标;网页/画布类若无效,改传 move_cursor)"),
                since: inputBefore, expectedEvents: expectedEvents, counter: physical)
        }
        let ok = await poster.click(x: point.x, y: point.y, button: button, clickCount: count)
        // CGEvent 无回执 → delivered;发送失败 = 确定未投递 → rejected
        let result = ok ? ToolResult(effect: .delivered, detail: "已\(count == 2 ? "双击" : "点击") \(target)")
                        : ToolResult(effect: .rejected, detail: "点击失败")
        return Self.notingPhysicalInput(result, since: inputBefore, expectedEvents: expectedEvents, counter: physical)
    }

    /// 动作期间检测到真人鼠标输入(计数增量减去自报事件数)→ 追加警示;
    /// 只诚实回报,不中断序列(票 A-3:竞争检测)。计数器经参数注入。
    static func notingPhysicalInput(_ result: ToolResult, since inputBefore: Int64, expectedEvents: Int64,
                                    counter: @Sendable () -> Int64) -> ToolResult {
        guard counter() - inputBefore - expectedEvents > 0 else { return result }
        return ToolResult(ok: result.ok,
                          detail: result.detail + "(注意:执行期间检测到你的鼠标活动,结果可能受影响)",
                          image: result.image, effect: result.effect)
    }

    /// 前台他应用 pid(定向投递目标;前台是 Vela 自身 → nil)。
    /// NSWorkspace 直读:Vela 是带 runloop 的 app,不踩 daemon 冻结坑(cua #5045)。
    static let frontmostForeignPID: @Sendable () async -> pid_t? = {
        let own = ProcessInfo.processInfo.processIdentifier
        return await MainActor.run {
            NSWorkspace.shared.frontmostApplication
                .flatMap { $0.processIdentifier != own ? $0.processIdentifier : nil }
        }
    }
}

/// 票 C3(显示器拓扑):坐标只在采它时的显示器布局下有意义——拔/插显示器、改分辨率后,
/// 旧截图的坐标可能整体错位。能**强制**的那部分是全局并集:出了并集一定无效;
/// 并集内的错位无法免证检测,靠 look 结果的年龄标注 + 每轮重采兜底。
/// 读不到显示器信息时返回 infinite(fail-open:拦不住比全拦死好)。
/// 经工具参数注入(ClickTool/ScrollTool 的 screens),不做进程级可换状态。
enum ScreenGeometry {
    static let liveUnion: @Sendable () -> CGRect = {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return .infinite }
        return ids.prefix(Int(count)).reduce(CGRect.null) { $0.union(CGDisplayBounds($1)) }
    }
}

/// 用户物理输入竞争检测(票 A-3,Peekaboo 同思路):比对动作前后 HID 状态的
/// 鼠标事件计数,减去我们自己投递的事件数——余量为正 = 执行期间有真人鼠标输入。
/// 经工具参数注入(ClickTool 的 physical),不做进程级可换状态。
enum PhysicalInput {
    /// 真实现:mouseMoved + 左/右 mouseDown 计数之和(与用户物理输入同源的状态)
    static let liveCounter: @Sendable () -> Int64 = {
        [.mouseMoved, .leftMouseDown, .rightMouseDown].reduce(Int64(0)) {
            $0 + Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
    }
}

/// scroll:竖向滚动;传 ref 或 x/y 时先把鼠标移过去(滚的是鼠标下的区域)。
public struct ScrollTool: AgentTool {
    public let name = "scroll"
    public let description = "滚动。滚的是鼠标所在区域:传 ref 或 x/y 会先把鼠标移过去"
    public let parameters: [ToolParam] = [
        ToolParam(type: "number", name: "dy", description: "行数,正=向上滚,负=向下滚(±60 以内)"),
        ToolParam(type: "string", name: "ref", description: "在哪个元素上滚(可省)", required: false),
        ToolParam(type: "number", name: "x", description: "横坐标(可省)", required: false),
        ToolParam(type: "number", name: "y", description: "纵坐标(可省)", required: false),
    ]

    private let poster: EventSynthesizing
    private let elements: any ElementResolving
    /// 票 C3:显示器并集(注入点;默认=活动显示器布局,越界拒收用)
    private let screens: @Sendable () -> CGRect
    /// 滚的是鼠标下的区域:前台不是落点应用时先切过去;不给位置时鼠标下必须是落点应用的窗口
    private let foreground: ForegroundGuard

    public init(poster: EventSynthesizing, elements: any ElementResolving = EmptyElementTable(),
                screens: (@Sendable () -> CGRect)? = nil, foreground: ForegroundGuard = .inactive) {
        self.poster = poster
        self.elements = elements
        self.screens = screens ?? ScreenGeometry.liveUnion
        self.foreground = foreground
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let dy = call.number("dy"), abs(dy) <= 60, dy != 0 else {
            return .failure("scroll 需要 dy 行数(±60 以内,非 0)")
        }
        var point: CGPoint?
        var owner: pid_t?
        if let ref = nonEmpty(call.string("ref")) {
            guard let handle = elements.element(for: ref) else { return staleRef(ref) }
            guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
            point = CGPoint(x: frame.midX, y: frame.midY)
            owner = handle.ownerPID
        } else if let x = call.number("x"), let y = call.number("y") {
            point = CGPoint(x: x, y: y)
        }
        // 票 C3:越出显示器并集的坐标直接拒(显示器布局已变/幻觉坐标)
        if let point {
            let union = screens()
            if !union.isInfinite, !union.contains(point) {
                return ToolResult(effect: .rejected, detail: "坐标 (\(Int(point.x)),\(Int(point.y))) 在当前所有屏幕的范围之外(显示器布局可能已变)——重新 look 或换个目标")
            }
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        if let refusal = await foreground.prepare(owner: owner) { return refusal }
        if let point {
            _ = await poster.moveMouse(x: point.x, y: point.y)
            try? await Task.sleep(for: .milliseconds(40))
        } else if let refusal = foreground.refuseIfPointerNotOverTarget() {
            return refusal  // 没给位置、鼠标下不是落点应用的窗口:滚的会是别人
        }
        let ok = await poster.scroll(dyLines: dy)
        // CGEvent 无回执 → delivered;发送失败 = 确定未投递 → rejected
        return ok ? ToolResult(effect: .delivered, detail: "已滚动 \(Int(dy)) 行")
                  : ToolResult(effect: .rejected, detail: "滚动失败")
    }
}

// MARK: - 共用

func nonEmpty(_ s: String?) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
    return s
}

/// ref 查不到 = 屏幕已变、快照已换代(未投递,换法重试安全)。
func staleRef(_ ref: String) -> ToolResult {
    ToolResult(effect: .rejected, detail: "\(ref) 已失效(屏幕已变),请按最新屏幕观察里的编号重试")
}
