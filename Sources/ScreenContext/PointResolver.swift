import AppKit
@preconcurrency import ApplicationServices
import Foundation

// MARK: - 值类型

/// 用户指点到的元素(ADR-0019):已钉进本会话 ref 表,模型可直接 `click(ref:)`。
public struct PointedElement: Sendable, Equatable {
    public let ref: String
    public let role: String
    /// 已按隐私规则读取并清洗:单行、≤60 字符,输入框不含其内容
    public let label: String
    public let appName: String

    public init(ref: String, role: String, label: String, appName: String) {
        self.ref = ref
        self.role = role
        self.label = label
        self.appName = appName
    }
}

/// 指点命中节点的属性(升级判定 + 标签;值语义)。
public struct PointNodeInfo: Sendable, Equatable {
    public var role: String
    public var label: String
    /// 支持 AXPress(网页里可点的 div 常是 AXGroup + AXPress)
    public var pressable: Bool

    public init(role: String, label: String = "", pressable: Bool = false) {
        self.role = role
        self.label = label
        self.pressable = pressable
    }

    /// 读标签用的属性,按优先序(隐私,同 Scrawl `ax.rs`):
    /// 输入框永不读 AXValue(用户在里面打的字);窗口/应用永不读标题。
    static func labelAttributes(forRole role: String) -> [String] {
        if role == "AXWindow" || role == "AXApplication" { return [] }
        if SnapshotBuilder.textInputRoles.contains(role) {
            return [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
        }
        return [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPlaceholderValueAttribute]
    }
}

/// 标签清洗:取第一个非空,换行与连续空白折成一个空格,截 60 字符。
enum PointLabel {
    static let limit = 60

    static func make(title: String, desc: String, value: String, placeholder: String) -> String {
        first(of: [title, desc, value, placeholder])
    }

    static func first(of candidates: [String]) -> String {
        for raw in candidates {
            let folded = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
            if !folded.isEmpty { return String(folded.prefix(limit)) }
        }
        return ""
    }
}

// MARK: - 升到控件(纯逻辑,泛型于树读取器 → 单测用假树)

/// 指点用的 AX 树读取抽象:只读升级判定要的信息,不做整窗遍历。
public protocol PointTreeReading {
    associatedtype Node
    func info(_ node: Node) -> PointNodeInfo?
    func parent(_ node: Node) -> Node?
}

enum PointResolver {
    /// 落在这些部件上时向上找控件
    static let partRoles: Set<String> = ["AXStaticText", "AXImage", "AXGroup", "AXUnknown"]
    static let controlRoles: Set<String> = SnapshotBuilder.interactiveRoles.union(["AXCell", "AXRow"])
    static let maxClimb = 2
    /// 命中这些等于没指到具体元素
    static let containerRoles: Set<String> = ["AXWindow", "AXApplication"]

    static func isControl(_ info: PointNodeInfo) -> Bool {
        controlRoles.contains(info.role) || info.pressable
    }

    /// 命中节点 → 控件:命中的是部件则向上最多两级找控件,找不到留在命中点;
    /// 命中窗口/应用本体或超预算 → nil(由调用方按坐标兜底)。
    static func control<R: PointTreeReading>(
        from hit: R.Node, reader: R, shouldStop: () -> Bool = { false }
    ) -> (node: R.Node, info: PointNodeInfo)? {
        guard !shouldStop(), let hitInfo = reader.info(hit), !containerRoles.contains(hitInfo.role) else { return nil }
        guard partRoles.contains(hitInfo.role), !isControl(hitInfo) else { return (hit, hitInfo) }
        var node = hit
        for _ in 0..<maxClimb {
            guard !shouldStop() else { return nil }
            guard let up = reader.parent(node), let info = reader.info(up), !containerRoles.contains(info.role) else { break }
            if isControl(info) { return (up, info) }
            node = up
        }
        return (hit, hitInfo)
    }
}

// MARK: - 真实现(AX + 窗口列表)

/// 系统级 hit-test:点 → 该点下最上层**非本进程**窗口所属应用 → 该应用里的元素。
/// 先查窗口列表定应用(覆盖层是自家窗口时自然越过),再在应用元素上 hit-test——
/// 消息超时只设在这个应用元素上(0.1s),不动全局超时;卡死的 app 拖不住会话。
enum LivePointHitTest {
    static let messagingTimeout: Float = 0.1

    static func topmostForeignPID(at point: CGPoint) -> pid_t? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {  // 前到后
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, !FrontmostApp.isSelf(pid),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point)
            else { continue }
            return pid
        }
        return nil
    }

    static func element(at point: CGPoint, pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        return hit
    }
}

/// AX 读取:只读标签所需属性(隐私规则见 `PointNodeInfo.labelAttributes`),每个元素都设短超时。
struct LivePointReader: PointTreeReading {
    func info(_ node: AXUIElement) -> PointNodeInfo? {
        AXUIElementSetMessagingTimeout(node, LivePointHitTest.messagingTimeout)
        let role = AXSnapshotter.copyString(node, kAXRoleAttribute)
        guard !role.isEmpty else { return nil }
        let label = PointLabel.first(of: PointNodeInfo.labelAttributes(forRole: role).map { Self.string(node, $0) })
        var pressable = false
        if PointResolver.partRoles.contains(role) {
            var names: CFArray?
            pressable = AXUIElementCopyActionNames(node, &names) == .success
                && ((names as? [String])?.contains(kAXPressAction as String) ?? false)
        }
        return PointNodeInfo(role: role, label: label, pressable: pressable)
    }

    func parent(_ node: AXUIElement) -> AXUIElement? {
        AXSnapshotter.copyElement(node, kAXParentAttribute)
    }

    /// 字符串或数字(滑块/复选框的值是数字)
    private static func string(_ node: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &value) == .success else { return "" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }
}
