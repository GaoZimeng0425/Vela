import AppKit
@preconcurrency import ApplicationServices
import Foundation

// MARK: - 元素句柄(工具按 ref 操作)

/// AXPress 的结局。`uncertain` = 应用没及时回话(超时/cannotComplete),动作可能已入队执行——
/// 调用方**不得**再补一次坐标点击(会双击:消息发两遍、复选框点回原状,评审 H2)。
public enum PressOutcome: Sendable, Equatable {
    case pressed
    case unsupported
    case uncertain
}

/// 快照里一个元素的活句柄(AXUIElement 不外泄;值语义描述 + 动作)。
public protocol UIElementHandle: Sendable {
    /// 人读描述:"button「发送」"
    var summary: String { get }
    var isTextInput: Bool { get }
    /// 实时读 frame(元素可能已移动/消失;nil = 已失效)
    func currentFrame() -> CGRect?
    /// AXPress(按钮/链接/菜单项)
    func press() -> PressOutcome
    /// 设为焦点并**核实**焦点真的过去了(输入框「点进去」);false = 没过去
    func focus() -> Bool
}

/// 按 ref 取最近一次快照里的元素。
public protocol ElementResolving: Sendable {
    func element(for ref: String) -> (any UIElementHandle)?
}

// MARK: - 真实现

/// 前台窗口 AX 快照器:采快照并持有本轮 ref → 元素表(下一次快照整体替换)。
/// 同一实例由传感器(采)与工具(按 ref 操作)共享——组装层注入。
/// AX 调用是同步 IPC:本类方法应在非主线程调用(传感器/工具都在非隔离 async 上下文)。
public final class AXSnapshotter: ElementResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var table: [String: AXElementHandle] = [:]
    private var refs = RefAllocator<AXUIElement>()
    private var primedPIDs: Set<pid_t> = []
    private let builder: SnapshotBuilder
    private let wallBudget: Duration
    private let reader: ClosureAXReader
    private let frontmost: @Sendable () -> FrontmostApp?

    /// 单节点读取(测试注入点:护栏生效时应零调用)
    typealias NodeRead = (AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement])

    public init(
        builder: SnapshotBuilder = SnapshotBuilder(),
        wallBudget: Duration = .milliseconds(600),
        frontmost: (@Sendable () -> FrontmostApp?)? = nil,
        reader: ((AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement]))? = nil
    ) {
        self.builder = builder
        self.wallBudget = wallBudget
        self.reader = ClosureAXReader(body: reader ?? LiveAXReader().read)
        self.frontmost = frontmost ?? FrontmostApp.liveSource
        // 全局 AX 消息超时:卡死的 app 最多拖 1s(默认 6s)
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
    }

    /// 采前台应用焦点窗口的快照;读不到窗口时返回只有应用名的空快照。
    /// 前台是 Vela 自身或无前台:空快照、清 ref 表,绝不向自身进程发 AX(工单 22)。
    public func capture() -> AXSnapshot {
        guard let app = frontmost() else {
            replaceTable([:])
            return AXSnapshot(appName: "(未知)")
        }
        guard !app.isSelf else {
            replaceTable([:])
            return AXSnapshot(appName: "(无有效前台应用)")
        }
        let pid = app.pid
        let appElement = AXUIElementCreateApplication(pid)
        primeChromiumIfNeeded(appElement, pid: pid)

        let appName = app.localizedName ?? "(未知)"
        let bundleID = app.bundleID ?? ""
        guard let window = Self.copyElement(appElement, kAXFocusedWindowAttribute) else {
            replaceTable([:])
            return AXSnapshot(appName: appName, bundleID: bundleID)
        }

        let deadline = ContinuousClock.now.advanced(by: wallBudget)
        // 编号按元素身份跨快照稳定(CFEqual);capture 由会话串行调用,这里持锁只为与工具读表互斥
        let result = lock.withLock {
            defer { self.refs.commit() }
            return builder.build(
                root: window, reader: reader,
                shouldStop: { ContinuousClock.now > deadline },
                ref: { self.refs.ref(for: $0) })
        }
        replaceTable(result.handles.reduce(into: [:]) { table, entry in
            let element = result.elements.first { $0.ref == entry.key }
            table[entry.key] = AXElementHandle(
                element: entry.value, pid: pid,
                summary: element.map { "\(AXSnapshot.Element.shortRole($0.role))「\($0.label)」" } ?? entry.key,
                isTextInput: element?.isTextInput ?? false)
        })

        return AXSnapshot(
            appName: appName, bundleID: bundleID,
            windowTitle: Self.copyString(window, kAXTitleAttribute),
            elements: result.elements, texts: result.texts,
            selectedText: Self.selectedText(appElement), truncated: result.truncated)
    }

    public func element(for ref: String) -> (any UIElementHandle)? {
        lock.withLock { table[ref] }
    }

    /// 前台应用焦点元素的选中文字(Edit 快路径用;不做整窗快照,一次 IPC 级别的开销)。
    /// 前台是 Vela 自身或无前台:返回空,不发 AX(工单 22)。
    public func focusedSelectedText(limit: Int = 4000) -> String {
        guard let app = frontmost(), !app.isSelf else { return "" }
        guard let focused = Self.copyElement(AXUIElementCreateApplication(app.pid), kAXFocusedUIElementAttribute) else { return "" }
        return String(Self.copyString(focused, kAXSelectedTextAttribute).prefix(limit + 1))
    }

    // MARK: - 私有

    private func replaceTable(_ newTable: [String: AXElementHandle]) {
        lock.withLock { table = newTable }
    }

    /// Electron/Chromium 默认不暴露完整 AX 树;设 AXManualAccessibility 后才吐(每进程一次,
    /// 首轮可能还没生效,下一轮就有)。原生 app 不认这个属性,设了无副作用。
    private func primeChromiumIfNeeded(_ appElement: AXUIElement, pid: pid_t) {
        let isNew = lock.withLock { primedPIDs.insert(pid).inserted }
        guard isNew else { return }
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private static func selectedText(_ appElement: AXUIElement) -> String {
        guard let focused = copyElement(appElement, kAXFocusedUIElementAttribute) else { return "" }
        return String(copyString(focused, kAXSelectedTextAttribute).prefix(2000))
    }

    static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    static func copyString(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }
}

/// 活句柄真实现。
struct AXElementHandle: UIElementHandle, @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    let summary: String
    let isTextInput: Bool

    func currentFrame() -> CGRect? {
        LiveAXReader.frame(of: element)
    }

    func press() -> PressOutcome {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let actions = names as? [String], actions.contains(kAXPressAction as String)
        else { return .unsupported }
        switch AXUIElementPerformAction(element, kAXPressAction as CFString) {
        case .success: return .pressed
        case .cannotComplete: return .uncertain  // 超时/应用忙(按钮里开了模态框等):可能已执行
        default: return .unsupported
        }
    }

    func focus() -> Bool {
        // 工单 22 护栏:句柄只能来自他应用的快照,这里再拦一道自身 pid
        guard !FrontmostApp.isSelf(pid) else { return false }
        let app = AXUIElementCreateApplication(pid)
        // 设属性返回 success ≠ 焦点真过去了(窗口非 key、自定义编辑器):读回比对
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if isFocused(in: app) { return true }
        _ = AXUIElementSetAttributeValue(app, kAXFocusedUIElementAttribute as CFString, element)
        return isFocused(in: app)
    }

    private func isFocused(in app: AXUIElement) -> Bool {
        guard let focused = AXSnapshotter.copyElement(app, kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(focused, element)
    }
}

/// 擦除注入的读取闭包(SnapshotBuilder.build 的 R 要具体类型)。
struct ClosureAXReader: AXTreeReading {
    let body: AXSnapshotter.NodeRead
    func read(_ node: AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement]) { body(node) }
}

/// 批量读属性(每节点一次 IPC:AXUIElementCopyMultipleAttributeValues)。
struct LiveAXReader: AXTreeReading {
    private static let attributes: [String] = [
        kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXFocusedAttribute, kAXChildrenAttribute,
    ]
    /// 只对这些「可能可点」的容器角色额外查 action(每查一次多一次 IPC)
    private static let pressProbeRoles: Set<String> = ["AXGroup", "AXImage", "AXCell", "AXRow", "AXStaticText"]

    func read(_ node: AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement]) {
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node, Self.attributes as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == Self.attributes.count
        else { return (AXNodeInfo(role: ""), []) }

        func string(_ i: Int) -> String {
            if let s = values[i] as? String { return s }
            if let n = values[i] as? NSNumber { return n.stringValue }  // 滑块/复选框的值是数字
            return ""
        }
        func bool(_ i: Int, default fallback: Bool) -> Bool {
            (values[i] as? NSNumber)?.boolValue ?? fallback
        }
        let role = string(0)
        var info = AXNodeInfo(
            role: role, title: string(1), desc: string(2), value: Self.isAXValue(values[3]) ? "" : string(3),
            placeholder: string(4), frame: Self.frame(position: values[5], size: values[6]),
            enabled: bool(7, default: true), focused: bool(8, default: false))
        if Self.pressProbeRoles.contains(role), !(info.title.isEmpty && info.desc.isEmpty) {
            var names: CFArray?
            info.pressable = AXUIElementCopyActionNames(node, &names) == .success
                && ((names as? [String])?.contains(kAXPressAction as String) ?? false)
        }
        let children = (values[9] as? [AnyObject])?.compactMap { child -> AXUIElement? in
            CFGetTypeID(child) == AXUIElementGetTypeID() ? (child as! AXUIElement) : nil
        } ?? []
        return (info, children)
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size
        else { return nil }
        let rect = frame(position: position, size: size)
        return rect.width > 1 && rect.height > 1 ? rect : nil
    }

    private static func frame(position: AnyObject?, size: AnyObject?) -> CGRect {
        var point = CGPoint.zero
        var extent = CGSize.zero
        guard let position, let size, isAXValue(position), isAXValue(size),
              AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return .zero }
        return CGRect(origin: point, size: extent)
    }

    /// 批量读里缺失的属性以 AXValue(.axError) 占位;位置/尺寸也是 AXValue。
    private static func isAXValue(_ value: AnyObject) -> Bool {
        CFGetTypeID(value) == AXValueGetTypeID()
    }
}
