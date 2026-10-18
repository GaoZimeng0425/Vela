import AppKit
import ApplicationServices
import Foundation

// MARK: - 九工具各自实现(ADR-0010)

/// open_app:按名字(英文名/中文名/mdfind 兜底)打开应用。
public struct OpenAppTool: AgentTool {
    public let name = "open_app"
    public let risk = ToolRisk.safe
    public let description = "打开 macOS 应用(支持中文名/英文名)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "name", description: "应用名,如 微信/Safari/备忘录"),
    ]

    public init() {}

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let name = action.args["name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            return .failure("open_app 缺少应用名")
        }
        guard !name.contains("/") else { return .failure("应用名不合法") }
        let launched = await Self.open(name)
        return launched ? .success("已打开 \(name)") : .failure("找不到应用「\(name)」")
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

/// type_text:向当前焦点输入文字(注入器经协议注入,默认键盘兜底)。
public struct TypeTextTool: AgentTool {
    public let name = "type_text"
    public let risk = ToolRisk.safe
    public let description = "向当前焦点的输入框打字(插入文字)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "text", description: "要输入的完整文字"),
    ]

    private let typing: TextTyping

    public init(typing: TextTyping) {
        self.typing = typing
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let text = action.args["text"], !text.isEmpty else {
            return .failure("type_text 缺少文字")
        }
        guard text.count <= 3000 else { return .failure("文字太长(\(text.count) 字,上限 3000)") }
        return await typing.type(text)
    }
}

/// press_key:按组合键(门控规则表盯 enter/⌘Q,见 GateKeeper)。
public struct PressKeyTool: AgentTool {
    public let name = "press_key"
    public let risk = ToolRisk.safe  // 规则表负责高危组合;静态兜底保持直通(ADR-0009)
    public let description = "按组合键/热键(修饰键+主键)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "key", description: "键名,如 enter/esc/tab/delete/space/a-z/0-9/f1-f5 或组合 cmd+c、cmd+q、ctrl+shift+tab"),
    ]

    private let poster: EventSynthesizing

    public init(poster: EventSynthesizing) {
        self.poster = poster
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let key = action.args["key"]?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
            return .failure("press_key 缺少键名")
        }
        guard KeyChord.parse(key) != nil else {
            return .failure("键名不认识:\(key)(支持字母/数字/enter/esc/tab/delete/space/方向键/F1-F5 + cmd/ctrl/alt/shift 修饰)")
        }
        guard poster.canPostEvents else { return .failure("没有设备控制权限") }
        let ok = await poster.pressKeyChord(key)
        return ok ? .success("已按 \(key)") : .failure("按键发送失败:\(key)")
    }
}

/// click:全局坐标点击(坐标来自大脑看截图;主屏左上为原点)。
public struct ClickTool: AgentTool {
    public let name = "click"
    public let risk = ToolRisk.safe
    public let description = "点击屏幕坐标(主屏左上为 0,0;截图像素坐标即屏幕点坐标,可直接用)"
    public let parameters: [ToolParam] = [
        ToolParam(type: "number", name: "x", description: "横坐标(点)"),
        ToolParam(type: "number", name: "y", description: "纵坐标(点)"),
        ToolParam(type: "string", name: "button", description: "left(默认)或 right", required: false),
    ]

    private let poster: EventSynthesizing

    public init(poster: EventSynthesizing) {
        self.poster = poster
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let x = Double(action.args["x"] ?? ""), let y = Double(action.args["y"] ?? "") else {
            return .failure("click 缺少合法坐标(需要数字 x/y)")
        }
        let button = action.args["button"] ?? "left"
        guard button == "left" || button == "right" else { return .failure("button 只能 left/right") }
        guard poster.canPostEvents else { return .failure("没有设备控制权限") }
        let ok = await poster.click(x: x, y: y, button: button, clickCount: 1)
        return ok ? .success("已点击 (\(Int(x)),\(Int(y)))") : .failure("点击失败")
    }
}

/// move_mouse:移动光标。
public struct MoveMouseTool: AgentTool {
    public let name = "move_mouse"
    public let risk = ToolRisk.safe
    public let description = "移动鼠标到屏幕坐标"
    public let parameters: [ToolParam] = [
        ToolParam(type: "number", name: "x", description: "横坐标(点)"),
        ToolParam(type: "number", name: "y", description: "纵坐标(点)"),
    ]

    private let poster: EventSynthesizing

    public init(poster: EventSynthesizing) {
        self.poster = poster
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let x = Double(action.args["x"] ?? ""), let y = Double(action.args["y"] ?? "") else {
            return .failure("move_mouse 缺少合法坐标")
        }
        guard poster.canPostEvents else { return .failure("没有设备控制权限") }
        let ok = await poster.moveMouse(x: x, y: y)
        return ok ? .success("已移动到 (\(Int(x)),\(Int(y)))") : .failure("移动失败")
    }
}

/// scroll:竖向滚动。
public struct ScrollTool: AgentTool {
    public let name = "scroll"
    public let risk = ToolRisk.safe
    public let description = "在当前光标处滚动"
    public let parameters: [ToolParam] = [
        ToolParam(type: "number", name: "dy", description: "行数,正=向上滚,负=向下滚"),
    ]

    private let poster: EventSynthesizing

    public init(poster: EventSynthesizing) {
        self.poster = poster
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard let dy = Double(action.args["dy"] ?? ""), abs(dy) <= 60 else {
            return .failure("scroll 需要 dy 行数(±60 以内)")
        }
        guard poster.canPostEvents else { return .failure("没有设备控制权限") }
        let ok = await poster.scroll(dyLines: dy)
        return ok ? .success("已滚动 \(Int(dy)) 行") : .failure("滚动失败")
    }
}

/// select_all:⌘A 全选(编辑意图的第一步)。
public struct SelectAllTool: AgentTool {
    public let name = "select_all"
    public let risk = ToolRisk.safe
    public let description = "全选当前输入框内容(⌘A)"
    public let parameters: [ToolParam] = []

    private let poster: EventSynthesizing

    public init(poster: EventSynthesizing) {
        self.poster = poster
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard poster.canPostEvents else { return .failure("没有设备控制权限") }
        let ok = await poster.pressKeyChord("cmd+a")
        return ok ? .success("已全选") : .failure("全选失败")
    }
}

/// delete_selection:删除选中内容(选择即显式意图,直通——ADR-0009)。
public struct DeleteSelectionTool: AgentTool {
    public let name = "delete_selection"
    public let risk = ToolRisk.safe
    public let description = "删除当前选中的内容"
    public let parameters: [ToolParam] = []

    private let poster: EventSynthesizing

    public init(poster: EventSynthesizing) {
        self.poster = poster
    }

    public func execute(_ action: AgentAction) async -> ToolResult {
        guard poster.canPostEvents else { return .failure("没有设备控制权限") }
        let ok = await poster.pressKeyChord("delete")
        return ok ? .success("已删除选中内容") : .failure("删除失败")
    }
}

/// read_window_text:读前台窗口可见文本(AX,预算截断 ≤2K,回喂大脑)。
public struct ReadWindowTextTool: AgentTool {
    public let name = "read_window_text"
    public let risk = ToolRisk.safe
    public let description = "读当前前台窗口的可见文本(约 2000 字内),用于了解窗口内容再决策"
    public let parameters: [ToolParam] = []

    public init() {}

    public func execute(_ action: AgentAction) async -> ToolResult {
        let text = Self.read(budget: 2000)
        return text.isEmpty
            ? .failure("前台窗口读不到文本(可能无辅助功能权限或窗口无文本)")
            : .success(text)
    }

    /// AX 走读:前台 app → focusedWindow → 递归收 AXStaticText/AXTextArea 值,
    /// 预算内截断(Peekaboo 教训:AX 树批量读要设预算)。
    static func read(budget: Int) -> String {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return "" }
        return readWindowText(pid: pid, budget: budget)
    }

    static func readWindowText(pid: pid_t, budget: Int) -> String {
        let appElement = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let focused = window
        else { return "" }
        var collected = ""
        collectText(from: focused as! AXUIElement, budget: budget, into: &collected)
        return collected
    }

    /// 深度/广度受限遍历:超预算即停。
    private static func collectText(from element: AXUIElement, budget: Int, into output: inout String) {
        guard output.count < budget else { return }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        let roleName = role as? String ?? ""
        if roleName == "AXStaticText" || roleName == "AXTextArea" || roleName == "AXTextField" {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
               let text = value as? String, !text.isEmpty {
                output += text + "\n"
            }
        }
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement]
        else { return }
        for kid in kids.prefix(60) {  // 每层最多 60 个子节点
            collectText(from: kid, budget: budget, into: &output)
            if output.count >= budget { return }
        }
    }
}
