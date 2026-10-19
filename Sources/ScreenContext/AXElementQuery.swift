import ApplicationServices
import CoreGraphics
import Foundation

/// AX 元素查询(预算式;「点搜索框」语义定位的地基,评审④)。
/// 与 AXTextReader 同址维护:全仓 AX 只此一家。
public enum AXElementQuery {
    /// 一个可交互元素的快照(值语义,可跨线程;AXUIElement 句柄不外泄)。
    public struct ElementInfo: Sendable, Equatable {
        public let role: String        // AXButton / AXTextField / …
        public let title: String       // kAXTitle(按钮文字/标签)
        public let value: String       // kAXValue(输入框内容/静态文本)
        public let center: CGPoint     // 屏幕坐标(点);取不到为 .zero
        public let frameText: String   // 人读位置 "x,y 宽x高"

        public init(role: String, title: String, value: String, center: CGPoint, frameText: String) {
            self.role = role
            self.title = title
            self.value = value
            self.center = center
            self.frameText = frameText
        }
    }

    /// 过滤条件(全 nil = 不过滤,只按预算收);匹配大小写不敏感、contains。
    public struct Filter: Sendable, Equatable {
        public let role: String?    // 接受短名("button")或全名("AXButton")
        public let name: String?    // 匹配 title(或 value,兼容无 title 的文本)
        public let value: String?
        public let limit: Int

        public init(role: String? = nil, name: String? = nil, value: String? = nil, limit: Int = 8) {
            self.role = role
            self.name = name
            self.value = value
            self.limit = limit
        }

        public var isEmpty: Bool { role == nil && name == nil && value == nil }
    }

    /// 前台窗口内按过滤条件找元素(BFS,节点/深度双预算,绝不让大窗口拖死)。
    public static func findElements(pid: pid_t, filter: Filter) -> [ElementInfo] {
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let focused = window
        else { return [] }
        var results: [ElementInfo] = []
        var visited = 0
        walk(focused as! AXUIElement, filter: filter, visited: &visited,
             nodeBudget: 400, results: &results)
        return results
    }

    /// 对匹配元素执行主操作(AXPress 优先;文本类改为聚焦;都不行返回 false)。
    /// 返回给人读的结果描述。
    @discardableResult
    public static func activate(pid: pid_t, filter: Filter) -> String? {
        guard let best = findElements(pid: pid, filter: filter).first else { return nil }
        guard let handle = findHandle(pid: pid, filter: filter) else { return nil }

        // 1) AXPress(按钮/菜单项/链接等)
        var actions: CFArray?
        if AXUIElementCopyActionNames(handle, &actions) == .success,
           let names = actions as? [String],
           names.contains(kAXPressAction as String) {
            if AXUIElementPerformAction(handle, kAXPressAction as CFString) == .success {
                return "已点击 \(describe(best))"
            }
        }
        // 2) 文本类:聚焦即可(等效"点进输入框")
        if best.role.contains("Text") {
            let app = AXUIElementCreateApplication(pid)
            if AXUIElementSetAttributeValue(app, kAXFocusedUIElementAttribute as CFString, handle) == .success {
                return "已聚焦 \(describe(best))"
            }
        }
        return nil
    }

    // MARK: - 纯逻辑(单测覆盖)

    /// role 匹配:短名(button)与全名(AXButton)互认,大小写不敏感。
    public static func roleMatches(actual: String, wanted: String) -> Bool {
        let a = actual.lowercased()
        let w = wanted.lowercased()
        let fullName = w.hasPrefix("ax") ? w : "ax" + w
        return a == w || a == fullName
    }

    /// 过滤匹配(role 精确族匹配;name/value contains)。
    public static func matches(_ info: ElementInfo, filter: Filter) -> Bool {
        if let role = filter.role, !roleMatches(actual: info.role, wanted: role) { return false }
        if let name = filter.name {
            let needle = name.lowercased()
            guard info.title.lowercased().contains(needle)
                || info.value.lowercased().contains(needle) else { return false }
        }
        if let value = filter.value, !info.value.lowercased().contains(value.lowercased()) { return false }
        return true
    }

    /// 人读描述:"按钮「搜索」(x,y)"。
    public static func describe(_ info: ElementInfo) -> String {
        let label = info.title.isEmpty ? String(info.value.prefix(12)) : info.title
        let shortRole = info.role.hasPrefix("AX") ? String(info.role.dropFirst(2)) : info.role
        return "\(shortRole)「\(label)」\(info.center == .zero ? "" : "(\(Int(info.center.x)),\(Int(info.center.y)))")"
    }

    // MARK: - 遍历(私有)

    private static func walk(
        _ element: AXUIElement, filter: Filter, visited: inout Int,
        nodeBudget: Int, results: inout [ElementInfo]
    ) {
        guard visited < nodeBudget, results.count < filter.limit else { return }
        visited += 1

        let info = snapshot(element)
        if !filter.isEmpty, Self.matches(info, filter: filter) {
            results.append(info)
        }

        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement]
        else { return }
        for kid in kids.prefix(80) {
            walk(kid, filter: filter, visited: &visited, nodeBudget: nodeBudget, results: &results)
            if results.count >= filter.limit { return }
        }
    }

    private static func snapshot(_ element: AXUIElement) -> ElementInfo {
        func string(_ attr: String) -> String {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attr as CFString, &v) == .success
                ? (v as? String ?? "") : ""
        }
        var center = CGPoint.zero
        var frameText = ""
        var position: CFTypeRef?
        var size: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
           AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success {
            var p = CGPoint.zero, s = CGSize.zero
            if AXValueGetValue(position as! AXValue, .cgPoint, &p),
               AXValueGetValue(size as! AXValue, .cgSize, &s), s.width > 1, s.height > 1 {
                center = CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
                frameText = "\(Int(p.x)),\(Int(p.y)) \(Int(s.width))x\(Int(s.height))"
            }
        }
        return ElementInfo(
            role: string(kAXRoleAttribute), title: string(kAXTitleAttribute),
            value: string(kAXValueAttribute), center: center, frameText: frameText)
    }

    /// 重新定位第一个匹配元素的活句柄(供 activate 用;与 findElements 同序)。
    private static func findHandle(pid: pid_t, filter: Filter) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let focused = window
        else { return nil }
        var visited = 0
        var result: AXUIElement?
        walkHandle(focused as! AXUIElement, filter: filter, visited: &visited, result: &result)
        return result
    }

    private static func walkHandle(
        _ element: AXUIElement, filter: Filter, visited: inout Int, result: inout AXUIElement?
    ) {
        guard result == nil, visited < 400 else { return }
        visited += 1
        if matches(snapshot(element), filter: filter) {
            result = element
            return
        }
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement]
        else { return }
        for kid in kids.prefix(80) {
            walkHandle(kid, filter: filter, visited: &visited, result: &result)
            if result != nil { return }
        }
    }
}
