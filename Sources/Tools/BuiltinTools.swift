import AppKit
import Foundation
import AgentCore
import ScreenContext

// MARK: - 六个工具(ADR-0011:ref 语义定位优先,坐标兜底)

/// open_app:按名字(英文名/中文名/mdfind 兜底)打开应用。
public struct OpenAppTool: AgentTool {
    public let name = "open_app"
    public let description = "打开 macOS 应用(支持中文名/英文名)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "应用名,如 微信/Safari/备忘录"),
    ]

    public init() {}

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return .failure("open_app 缺少应用名")
        }
        guard !name.contains("/") else { return .failure("应用名不合法") }
        let launched = await Self.open(name)
        // launched = open 命令退出码 0:进程已拉起但没核实到前台 → delivered;
        // 找不到应用 = 目标解析失败,未投递 → rejected
        return launched ? ToolResult(effect: .delivered, detail: "已打开 \(name)")
                        : ToolResult(effect: .rejected, detail: "找不到应用「\(name)」")
    }

    /// `open -a` → 应用目录扫描(文件名/Info.plist/lproj)→ mdfind 显示名。
    static func open(_ name: String) async -> Bool {
        let first = Process()
        first.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        first.arguments = ["-a", name]
        do {
            try await first.run()
            first.waitUntilExit()
            if first.terminationStatus == 0 { return true }
        } catch {}
        if let path = resolveAppPath(named: name) { return await openPath(path) }
        if let path = spotlightAppPath(named: name) { return await openPath(path) }
        return false
    }

    @Sendable static func openPath(_ path: String) async -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [path]
        do {
            try await process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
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

    /// Spotlight 显示名查询(系统 App 中文名只在这里)。
    @Sendable static func spotlightAppPath(named name: String) -> String? {
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        let query = "kMDItemDisplayName == '\(escaped)' && kMDItemContentType == 'com.apple.application-bundle'"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = [query]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return out.split(separator: "\n").first { $0.hasSuffix(".app") }.map(String.init)
        } catch {
            return nil
        }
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

    public init(typing: TextTyping, elements: any ElementResolving = EmptyElementTable(), poster: EventSynthesizing = CGEventPoster()) {
        self.typing = typing
        self.elements = elements
        self.poster = poster
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let text = call.string("text"), !text.isEmpty else {
            return .failure("type_text 缺少文字")
        }
        guard text.count <= 3000 else { return .failure("文字太长(\(text.count) 字,上限 3000)") }
        if let ref = nonEmpty(call.string("ref")) {
            guard let handle = elements.element(for: ref) else { return staleRef(ref) }
            if !handle.focus() {
                guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
                guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
                _ = await poster.click(x: frame.midX, y: frame.midY, button: "left", clickCount: 1)
            }
            try? await Task.sleep(for: .milliseconds(80))  // 等焦点落定再注入
        }
        return await typing.type(text)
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

    public init(poster: EventSynthesizing) {
        self.poster = poster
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

    public init(
        poster: EventSynthesizing,
        elements: any ElementResolving = EmptyElementTable(),
        frontmostPID: (@Sendable () async -> pid_t?)? = nil,
        pointOwnerPID: (@Sendable (CGPoint) -> pid_t?)? = nil
    ) {
        self.poster = poster
        self.elements = elements
        self.frontmostPID = frontmostPID ?? Self.frontmostForeignPID
        self.pointOwnerPID = pointOwnerPID ?? CoordinateOwnership.ownerPID(at:)
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        let button = call.string("button") ?? "left"
        guard button == "left" || button == "right" else { return .failure("button 只能 left/right") }
        let count = Int(call.number("count") ?? 1)
        guard count == 1 || count == 2 else { return .failure("count 只能 1 或 2") }

        let point: CGPoint
        let target: String
        if let ref = nonEmpty(call.string("ref")) {
            guard let handle = elements.element(for: ref) else { return staleRef(ref) }
            // 语义通道:左键单击优先 AXPress / 聚焦(不动鼠标,不怕坐标偏)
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
        } else if let x = call.number("x"), let y = call.number("y") {
            point = CGPoint(x: x, y: y)
            target = "(\(Int(x)),\(Int(y)))"
            // 落点 hit-test 命中能按的控件 → 改走 AXPress(不动鼠标,截图坐标偏几像素也点得中)。
            // 输入框不改道:点进输入框的位置决定光标落点,聚焦会丢掉它
            if button == "left", count == 1, let handle = elements.element(at: point), !handle.isTextInput {
                switch handle.press() {
                case .pressed:
                    return ToolResult(effect: .delivered, detail: "已点击 \(target) 处的 \(handle.summary)")
                case .uncertain:
                    return ToolResult(effect: .uncertain, detail: "已触发 \(target) 处的 \(handle.summary)(应用响应慢,请看下一轮观察确认是否生效)")
                case .unsupported:
                    break  // 照原坐标点
                }
            }
        } else {
            return .failure("click 需要 ref,或数字坐标 x/y")
        }
        // 票 C3:出了所有活动显示器的并集 = 坐标一定无效(旧布局截图的坐标/幻觉坐标),
        // 诚实拒绝而不是点到屏幕外
        let screens = ScreenGeometry.displayUnion()
        if !screens.isInfinite, !screens.contains(point) {
            return ToolResult(effect: .rejected, detail: "坐标 \(target) 在当前所有屏幕的范围之外(可能来自显示器布局已变的旧截图)——重新 look 或换个目标")
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        // 票 A-3 点击阶梯:hit-test 改道(上方)→ 定向投递(不动鼠标)→ 物理点击(显式)。
        // 阶梯间绝不自动连发:定向投递无回执,补一次物理点击就是双击——
        // 模型看下一轮观察,必要时带着 move_cursor 重来(词表 delivered 标签即此指引)。
        // 票 C4:定向目标优先取**该点的属主**(坐标可能属于截图里非前台的可见窗口),
        // 解析不出(自家窗口盖住/浮动层)才回退前台。
        let wantPhysical = nonEmpty(call.string("move_cursor")) == "true"
        let expectedEvents = 1 + Int64(max(1, count)) * 2  // move + 每击 down/up(竞争检测扣除自报数)
        let inputBefore = PhysicalInput.counter()
        // await 不能进 ?? 的自动闭包:先取前台,再合成目标(属主优先,前台回退)
        let frontmost = await frontmostPID()
        if !wantPhysical, let pid = pointOwnerPID(point) ?? frontmost,
           await poster.targetedClick(pid: pid, x: point.x, y: point.y, button: button, clickCount: count) {
            return Self.notingPhysicalInput(
                ToolResult(effect: .delivered,
                           detail: "已\(count == 2 ? "双击" : "点击") \(target)(定向投递未动鼠标;网页/画布类若无效,改传 move_cursor)"),
                since: inputBefore, expectedEvents: expectedEvents)
        }
        let ok = await poster.click(x: point.x, y: point.y, button: button, clickCount: count)
        // CGEvent 无回执 → delivered;发送失败 = 确定未投递 → rejected
        let result = ok ? ToolResult(effect: .delivered, detail: "已\(count == 2 ? "双击" : "点击") \(target)")
                        : ToolResult(effect: .rejected, detail: "点击失败")
        return Self.notingPhysicalInput(result, since: inputBefore, expectedEvents: expectedEvents)
    }

    /// 动作期间检测到真人鼠标输入(计数增量减去自报事件数)→ 追加警示;
    /// 只诚实回报,不中断序列(票 A-3:竞争检测)。
    static func notingPhysicalInput(_ result: ToolResult, since inputBefore: Int64, expectedEvents: Int64) -> ToolResult {
        guard PhysicalInput.counter() - inputBefore - expectedEvents > 0 else { return result }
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
enum ScreenGeometry {
    static let liveUnion: @Sendable () -> CGRect = {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return .infinite }
        return ids.prefix(Int(count)).reduce(CGRect.null) { $0.union(CGDisplayBounds($1)) }
    }

    private static let box = LockedBox<@Sendable () -> CGRect>(liveUnion)

    /// 当前活动显示器的全局并集(测试可注入)
    static var displayUnion: @Sendable () -> CGRect { box.get }
    static func setDisplayUnion(_ body: @escaping @Sendable () -> CGRect) { box.set(body) }
}

/// 用户物理输入竞争检测(票 A-3,Peekaboo 同思路):比对动作前后 HID 状态的
/// 鼠标事件计数,减去我们自己投递的事件数——余量为正 = 执行期间有真人鼠标输入。
/// 计数器可注入(单测;Swift 6 下全局可变状态装进 let 锁盒)。
enum PhysicalInput {
    /// 真实现:mouseMoved + 左/右 mouseDown 计数之和(与用户物理输入同源的状态)
    static let liveCounter: @Sendable () -> Int64 = {
        [.mouseMoved, .leftMouseDown, .rightMouseDown].reduce(Int64(0)) {
            $0 + Int64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
    }

    private static let box = LockedBox<@Sendable () -> Int64>(liveCounter)

    /// 当前计数器(默认 liveCounter;测试可替换)
    static var counter: @Sendable () -> Int64 { box.get }
    static func setCounter(_ body: @escaping @Sendable () -> Int64) { box.set(body) }
}

/// Swift 6 并发安全的可变盒。
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var get: T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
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

    public init(poster: EventSynthesizing, elements: any ElementResolving = EmptyElementTable()) {
        self.poster = poster
        self.elements = elements
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let dy = call.number("dy"), abs(dy) <= 60, dy != 0 else {
            return .failure("scroll 需要 dy 行数(±60 以内,非 0)")
        }
        var point: CGPoint?
        if let ref = nonEmpty(call.string("ref")) {
            guard let handle = elements.element(for: ref) else { return staleRef(ref) }
            guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
            point = CGPoint(x: frame.midX, y: frame.midY)
        } else if let x = call.number("x"), let y = call.number("y") {
            point = CGPoint(x: x, y: y)
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        if let point {
            // 票 C3:越出显示器并集的坐标直接拒(显示器布局已变/幻觉坐标)
            let screens = ScreenGeometry.displayUnion()
            if !screens.isInfinite, !screens.contains(point) {
                return ToolResult(effect: .rejected, detail: "坐标 (\(Int(point.x)),\(Int(point.y))) 在当前所有屏幕的范围之外(显示器布局可能已变)——重新 look 或换个目标")
            }
            _ = await poster.moveMouse(x: point.x, y: point.y)
            try? await Task.sleep(for: .milliseconds(40))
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
