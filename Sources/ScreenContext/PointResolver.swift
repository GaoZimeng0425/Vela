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

/// 选择器(ADR-0050)悬停读到的节点链(值语义、Sendable,不含 AX 句柄):
/// 各级与下标对齐,`frames[0]` 是命中(最深)的那级,末位是应用根;
/// `defaultIndex` = 原图钉爬级规则会选的那级(不滚轮点一下,钉到的与原图钉相同)。
public struct ProbedChain: Sendable, Equatable {
    /// 每级的框(屏幕点,左上原点;读不出的记 .zero)
    public let frames: [CGRect]
    public let roles: [String]
    /// 已按隐私规则读取并清洗(窗口级是标题、应用级是应用名)
    public let labels: [String]
    /// 默认层级的下标
    public let defaultIndex: Int
    /// 指针所在的那扇他应用窗口的框(应用级高亮落在这扇窗口上;nil = 没查到)
    public let windowFrame: CGRect?
    public let appName: String
    /// 该点最上层是不是菜单级窗口(ADR-0057 决定 1):悬停读回时据此把覆盖窗提到菜单之上
    public let topmostIsMenu: Bool

    public init(frames: [CGRect], roles: [String], labels: [String], defaultIndex: Int,
                windowFrame: CGRect?, appName: String, topmostIsMenu: Bool = false) {
        self.frames = frames
        self.roles = roles
        self.labels = labels
        self.defaultIndex = defaultIndex
        self.windowFrame = windowFrame
        self.appName = appName
        self.topmostIsMenu = topmostIsMenu
    }

    /// 应用根(末位)的下标;空链不可能(命中节点总在)
    public var appIndex: Int { frames.count - 1 }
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

    /// 值即控件状态的角色(滑块刻度、复选框勾选、弹出按钮当前项):只有它们读 AXValue。
    /// 白名单而非黑名单——文字、标题、链接、单元格的 AXValue 可能是用户正在写的内容
    /// (富文本编辑器里的文字节点未必能找到外层输入框),一律不读。
    static let valueLabelRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXSlider", "AXIncrementor", "AXDisclosureTriangle",
    ]

    /// 读标签用的属性,按优先序 title → description → value → placeholder(隐私,同 Scrawl `ax.rs`):
    /// AXValue 只对白名单角色读(输入框永不读);窗口/应用永不读标题。
    static func labelAttributes(forRole role: String) -> [String] {
        if PointResolver.containerRoles.contains(role) { return [] }
        if valueLabelRoles.contains(role) {
            return [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPlaceholderValueAttribute]
        }
        return [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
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
    /// 只读角色(一次 IPC;向上找输入框用,不读任何文字)
    func role(_ node: Node) -> String?
    func info(_ node: Node) -> PointNodeInfo?
    func parent(_ node: Node) -> Node?
}

enum PointResolver {
    /// 落在这些部件上时向上找控件
    static let partRoles: Set<String> = ["AXStaticText", "AXImage", "AXGroup", "AXUnknown"]
    static let controlRoles: Set<String> = SnapshotBuilder.interactiveRoles.union(["AXCell", "AXRow"])
    static let maxClimb = 2
    /// 向上找输入框的深度:网页富文本编辑器的文字节点可在输入框下好几层
    static let inputSearchDepth = 6
    /// 坐标点击可改走 AXPress 的角色:按下与「在落点真点一下」等价。画布式 AXGroup、行、单元格、滑块不在内——
    /// AXPress 不带落点位置,行/单元格的 AXPress 在部分应用里是「打开」而非「选中」
    static let coordinatePressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXLink", "AXMenuItem", "AXTab", "AXDisclosureTriangle",
    ]
    /// 命中这些等于没指到具体元素
    static let containerRoles: Set<String> = ["AXWindow", "AXApplication"]

    static func isControl(_ info: PointNodeInfo) -> Bool {
        controlRoles.contains(info.role) || info.pressable
    }

    /// 命中节点 → 控件:命中的是部件则先看它是否在输入框里(是 → 指的就是该输入框,
    /// 按输入框规则读标签,绝不读出里面打的字);否则向上最多两级找控件,找不到留在命中点。
    /// 命中窗口/应用本体或超预算 → nil(由调用方按坐标兜底)。
    static func control<R: PointTreeReading>(
        from hit: R.Node, reader: R, shouldStop: () -> Bool = { false }
    ) -> (node: R.Node, info: PointNodeInfo)? {
        guard !shouldStop(), let hitRole = reader.role(hit), !containerRoles.contains(hitRole) else { return nil }
        if partRoles.contains(hitRole) {
            switch enclosingTextInput(of: hit, reader: reader, shouldStop: shouldStop) {
            case .outOfBudget:
                return nil
            case .found(let input):
                guard !shouldStop(), let info = reader.info(input) else { return nil }
                return (input, info)
            case .notInInput:
                break
            }
        }
        guard !shouldStop(), let hitInfo = reader.info(hit) else { return nil }
        guard partRoles.contains(hitInfo.role), !isControl(hitInfo) else { return (hit, hitInfo) }
        var node = hit
        for _ in 0..<maxClimb {
            guard !shouldStop() else { return nil }
            guard let up = reader.parent(node), let info = reader.info(up), !containerRoles.contains(info.role) else { break }
            if isControl(info) { return (up, info) }
            node = up
        }
        return shouldStop() ? nil : (hit, hitInfo)
    }

    private enum InputSearch<Node> {
        case found(Node)
        case notInInput
        case outOfBudget
    }

    // MARK: 取节点链(ADR-0050 选择器)

    /// 父链的硬上限:畸形树(父链成环)到顶就整链作废,不在预算里空转几百次 IPC、攒大数组。
    /// 正常应用父链到窗口/应用根只有几级;网页深嵌套超了 32 级按读不到兜底(不滚动轮就没有链)
    static let maxChainDepth = 32

    /// 命中节点起沿父链读到应用根,最深在前;每级读角色、标题、位置大小。
    /// 默认层级 = `control(from:)` 的爬级规则会选的那级,在链上找下标(行为与原图钉一致);
    /// 爬不出控件(命中窗口/应用本体)、父链超过硬上限或超预算 → nil,调用方不高亮、按没认出兜底。
    /// 泛型于树读取器 → 单测用假树(同 `control`);`frame`/`title`/`appRoot`/`same` 是
    /// 平台侧的读取口(位置大小、窗口标题、应用根、节点同一性),真实现走 AX,测试给假值
    static func chain<R: PointTreeReading>(
        from hit: R.Node, appName: String, windowFrame: CGRect?,
        reader: R,
        frame: (R.Node) -> CGRect?,
        title: (R.Node, String) -> String,
        appRoot: () -> R.Node?,
        same: (R.Node, R.Node) -> Bool,
        shouldStop: () -> Bool = { false },
        topmostIsMenu: Bool = false
    ) -> (nodes: [R.Node], chain: ProbedChain)? {
        guard !shouldStop(), let (controlNode, _) = control(from: hit, reader: reader, shouldStop: shouldStop) else { return nil }
        // 父链走到头(应用根没有父);中途断了(超预算、父属性读不到)由下面的应用根兜底补上
        var nodes: [R.Node] = [hit]
        var current = hit
        var depth = 1 // 命中节点算一级
        while !shouldStop(), depth < Self.maxChainDepth, let up = reader.parent(current) {
            nodes.append(up)
            current = up
            depth += 1
        }
        // 停下来时还没到根(父链断了另说,由应用根兜底):成环或超深的畸形树,整链作废
        if depth >= Self.maxChainDepth, reader.parent(current) != nil { return nil }
        if let root = appRoot(), !nodes.contains(where: { same($0, root) }) { nodes.append(root) }
        var frames: [CGRect] = []
        var roles: [String] = []
        var labels: [String] = []
        for node in nodes {
            guard !shouldStop(), let info = reader.info(node) else { return nil }
            var label = info.label
            if info.role == "AXWindow" { label = PointLabel.first(of: [title(node, info.role)]) } // 窗口级写标题
            if info.role == "AXApplication" { label = appName } // 应用级写应用名
            let rect = frame(node) ?? .zero
            frames.append(rect.width > 1 && rect.height > 1 ? rect : .zero)
            roles.append(info.role)
            labels.append(label)
        }
        guard let defaultIndex = nodes.firstIndex(where: { same($0, controlNode) }) else { return nil }
        return (nodes, ProbedChain(frames: frames, roles: roles, labels: labels, defaultIndex: defaultIndex,
                                   windowFrame: windowFrame, appName: appName, topmostIsMenu: topmostIsMenu))
    }

    /// 向上找包住它的输入框(只读角色,不读任何文字)。
    private static func enclosingTextInput<R: PointTreeReading>(
        of node: R.Node, reader: R, shouldStop: () -> Bool
    ) -> InputSearch<R.Node> {
        var current = node
        for _ in 0..<inputSearchDepth {
            guard !shouldStop() else { return .outOfBudget }
            guard let up = reader.parent(current), let role = reader.role(up), !containerRoles.contains(role) else { break }
            if SnapshotBuilder.textInputRoles.contains(role) { return .found(up) }
            current = up
        }
        return .notInInput
    }
}

// MARK: - 真实现(AX + 窗口列表)

/// 系统级 hit-test:点 → 该点下最上层**非本进程**窗口所属应用 → 该应用里的元素。
/// 先查窗口列表定应用(覆盖层是自家窗口时自然越过),再在应用元素上 hit-test——
/// 消息超时只设在这个应用元素上(0.1s),不动全局超时;卡死的 app 拖不住会话。
public enum LivePointHitTest {
    static let messagingTimeout: Float = 0.1

    /// 菜单级窗口的两级(ADR-0057 决定 1,窗口服务层级口径照 Loupe 收窄):主菜单栏与弹出菜单,
    /// 取系统常量(`CGWindowLevelForKey`;窗口清单的 layer 就是它,与 `PidWindows` 认主菜单栏同一个写法,
    /// 这台系统上分别是 24 与 101)。状态项、Dock、tooltip(200)都不算——放宽只认这两级
    static let menuLevels: Set<Int> = [
        Int(CGWindowLevelForKey(.mainMenuWindow)),
        Int(CGWindowLevelForKey(.popUpMenuWindow)),
    ]

    /// `selfWindowBlocks`:自家窗口盖住该点时返回 nil(坐标点击用);默认越过(指点的覆盖层就是自家窗口)。
    /// 自家「对点击不存在」的窗口(`ClickThroughWindows`,指点的覆盖窗)两条路都越过:
    /// 它平时全穿透,挡住这一点的其实是它下面的窗口。
    /// `allowMenu`:最上层是菜单级窗口(24/101)也认(ADR-0057)——只在选择器的取链与钉住上打开
    /// (悬停读链与点一下钉),坐标点击等其余调用方不传,守卫原样保留
    static func topmostForeignPID(at point: CGPoint, selfWindowBlocks: Bool = false,
                                  allowMenu: Bool = false) -> pid_t? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        return topmostForeignPID(at: point, in: windows, selfWindowBlocks: selfWindowBlocks,
                                 clickThrough: ClickThroughWindows.current, allowMenu: allowMenu)
    }

    /// 纯函数(测试喂合成的窗口清单):清单前到后。`clickThrough`:对点击不存在的自家窗口号
    static func topmostForeignPID(at point: CGPoint, in windows: [[String: Any]], selfWindowBlocks: Bool,
                                  clickThrough: Set<CGWindowID>, allowMenu: Bool = false) -> pid_t? {
        guard let entry = topmostForeignEntry(at: point, in: windows,
                                              selfWindowBlocks: selfWindowBlocks, clickThrough: clickThrough)
        else { return nil }
        // 最上层盖住该点的是普通窗口(层 0)才查;allowMenu 时菜单级(24/101)也查;
        // 其余(Dock、浮动面板、tooltip、悬浮覆盖层)→ nil,走坐标兜底——不越过它去钉下面那个应用的元素(会钉错)
        return entry.layer == 0 || (allowMenu && Self.menuLevels.contains(entry.layer ?? -1)) ? entry.pid : nil
    }

    /// 该点最上层的他应用窗口是不是菜单级(ADR-0057):选择器悬停读链带回,
    /// 悬停据此把覆盖窗提到菜单之上(真实现走窗口清单,与 `topmostForeignPID` 同一张表)
    static func topmostIsMenuWindow(at point: CGPoint) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return false }
        return topmostIsMenuWindow(at: point, in: windows, clickThrough: ClickThroughWindows.current)
    }

    /// 纯函数(测试喂合成的窗口清单):清单前到后,第一个盖住该点的他应用窗口的层级是菜单级
    static func topmostIsMenuWindow(at point: CGPoint, in windows: [[String: Any]],
                                    clickThrough: Set<CGWindowID>) -> Bool {
        guard let entry = topmostForeignEntry(at: point, in: windows,
                                              selfWindowBlocks: false, clickThrough: clickThrough)
        else { return false }
        return Self.menuLevels.contains(entry.layer ?? -1)
    }

    /// 两个判定的共用遍历:盖住该点的最上层他应用窗口(pid 与层级)。清单前到后
    private static func topmostForeignEntry(
        at point: CGPoint, in windows: [[String: Any]], selfWindowBlocks: Bool, clickThrough: Set<CGWindowID>
    ) -> (pid: pid_t, layer: Int?)? {
        for window in windows { // 前到后
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point)
            else { continue }
            if FrontmostApp.isSelf(pid) {
                let number = (window[kCGWindowNumber as String] as? NSNumber).map { CGWindowID($0.uint32Value) }
                if selfWindowBlocks, number.map({ clickThrough.contains($0) }) != true { return nil }
                continue
            }
            return (pid, window[kCGWindowLayer as String] as? Int)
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

    // MARK: 截图取窗(ADR-0019 决策 4:点一下 = 取点下窗口的整窗)

    /// 该点下最上层**非本进程**普通窗口(层 0)的范围(CG 窗口坐标,与指点手势同系),规则与
    /// `topmostForeignPID` 相同:自家的窗口越过(覆盖窗、工具栏不在图里也不算点到的),最上层是浮动层
    /// (菜单栏、Dock、面板)就不认,调用方回整屏。查不到 = nil
    public static func topmostForeignWindowBounds(at point: CGPoint) -> CGRect? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        return topmostForeignWindowBounds(at: point, in: windows)
    }

    /// 纯函数(测试喂合成的窗口清单):清单前到后
    static func topmostForeignWindowBounds(at point: CGPoint, in windows: [[String: Any]]) -> CGRect? {
        for window in windows { // 前到后
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point)
            else { continue }
            if FrontmostApp.isSelf(pid) { continue } // 自家的越过,看底下的
            return (window[kCGWindowLayer as String] as? Int) == 0 ? rect : nil
        }
        return nil
    }
}

/// 显示器整块范围(CG 全局坐标,与指点手势同系):截图「点不到窗口就取整屏」用
public enum DisplayFrames {
    /// 包住这个屏幕点的显示器;没有就 nil。用在线清单不用活动清单:显示器睡眠时活动清单数出 0 块,
    /// 在线的还能给出范围(截图由 ScreenCaptureKit 那头自己失败)
    public static func frame(containing point: CGPoint) -> CGRect? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success, count > 0 else { return nil }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }.first { $0.contains(point) }
    }
}

/// AX 读取:只读标签所需属性(隐私规则见 `PointNodeInfo.labelAttributes`),每个元素都设短超时;
/// 每次 IPC 前查预算(卡死的应用每次 IPC 最多拖 0.1s,预算到即停)。
struct LivePointReader: PointTreeReading {
    let expired: () -> Bool

    func role(_ node: AXUIElement) -> String? {
        guard !expired() else { return nil }
        AXUIElementSetMessagingTimeout(node, LivePointHitTest.messagingTimeout)
        let role = AXSnapshotter.copyString(node, kAXRoleAttribute)
        return role.isEmpty ? nil : role
    }

    func info(_ node: AXUIElement) -> PointNodeInfo? {
        guard let role = role(node) else { return nil }
        var texts: [String] = []
        for attribute in PointNodeInfo.labelAttributes(forRole: role) {
            guard !expired() else { return nil }
            texts.append(Self.string(node, attribute))
        }
        let label = PointLabel.first(of: texts)
        var pressable = false
        if PointResolver.partRoles.contains(role), !expired() {
            var names: CFArray?
            pressable = AXUIElementCopyActionNames(node, &names) == .success
                && ((names as? [String])?.contains(kAXPressAction as String) ?? false)
        }
        return PointNodeInfo(role: role, label: label, pressable: pressable)
    }

    func parent(_ node: AXUIElement) -> AXUIElement? {
        guard !expired() else { return nil }
        AXUIElementSetMessagingTimeout(node, LivePointHitTest.messagingTimeout)
        return AXSnapshotter.copyElement(node, kAXParentAttribute)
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

/// 票 C4(属主校验):坐标的属主 = 最上层盖住该点的普通(layer 0)他应用窗口的 pid。
/// 坐标点击的定向投递用它当目标,而不是盲目发前台——模型给的坐标可能来自截图里
/// **非前台**的可见窗口;发到前台进程 = 发错对象。自家窗口盖住该点 / 属主是菜单栏、
/// Dock 之类的浮动层 → nil(调用方回退前台目标)。
public enum CoordinateOwnership {
    public static func ownerPID(at point: CGPoint) -> pid_t? {
        LivePointHitTest.topmostForeignPID(at: point, selfWindowBlocks: true)
    }

    /// 一次坐标点击真正接到的应用(点击工具与门控共用):要了前台(工具只肯点目标自己的窗口)、
    /// 或目标在后台:目标;其余:该点最上层窗口的属主,取不到退回前台应用。`frontmost` 是真正的前台(Vela 也算)
    public static func clickPID(at point: CGPoint, wantsForeground: Bool, landing: pid_t?, frontmost: pid_t?,
                                ownerPID: (CGPoint) -> pid_t? = ownerPID(at:)) -> pid_t? {
        if let landing, wantsForeground || landing != frontmost { return landing }
        return ownerPID(point) ?? frontmost
    }
}
