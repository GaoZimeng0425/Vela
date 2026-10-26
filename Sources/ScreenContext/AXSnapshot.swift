import CoreGraphics
import Foundation

// MARK: - 快照值类型

/// 一个 AX 节点的属性快照(一次批量读取;值语义,可跨线程)。
public struct AXNodeInfo: Sendable, Equatable {
    public var role: String
    public var title: String
    /// kAXDescription(图标按钮常只有它)
    public var desc: String
    public var value: String
    /// kAXPlaceholderValue(空输入框的提示文字)
    public var placeholder: String
    /// 屏幕坐标(点,左上原点;与 CGEvent 坐标同系)
    public var frame: CGRect
    public var enabled: Bool
    public var focused: Bool
    /// 支持 AXPress(网页里可点的 div 常是 AXGroup + AXPress)
    public var pressable: Bool

    public init(
        role: String, title: String = "", desc: String = "", value: String = "", placeholder: String = "",
        frame: CGRect = .zero, enabled: Bool = true, focused: Bool = false, pressable: Bool = false
    ) {
        self.role = role
        self.title = title
        self.desc = desc
        self.value = value
        self.placeholder = placeholder
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.pressable = pressable
    }
}

/// 前台窗口的语义快照:可交互元素(带 ref)+ 窗口文字 + 焦点/选区。
/// ref 只在本次快照内有效;下一次快照会重新编号(屏幕已变)。
public struct AXSnapshot: Sendable, Equatable {
    public struct Element: Sendable, Equatable {
        public let ref: String
        public let role: String
        public let label: String
        public let value: String
        public let frame: CGRect
        public let focused: Bool
        public let isTextInput: Bool

        public init(ref: String, role: String, label: String, value: String, frame: CGRect, focused: Bool, isTextInput: Bool) {
            self.ref = ref
            self.role = role
            self.label = label
            self.value = value
            self.frame = frame
            self.focused = focused
            self.isTextInput = isTextInput
        }

        public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

        /// AXButton → button;各种输入框统一 textfield(模型只需知道「能打字」)。
        public static func shortRole(_ role: String) -> String {
            if SnapshotBuilder.textInputRoles.contains(role) { return "textfield" }
            let bare = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
            return bare.lowercased()
        }
    }

    public let appName: String
    public let bundleID: String
    public let windowTitle: String
    public let elements: [Element]
    public let texts: [String]
    /// 焦点元素选中的文字(≤2K;Edit 类指令的锚点)
    public let selectedText: String
    /// 遍历因预算提前结束
    public let truncated: Bool

    public init(
        appName: String, bundleID: String = "", windowTitle: String = "", elements: [Element] = [],
        texts: [String] = [], selectedText: String = "", truncated: Bool = false
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.elements = elements
        self.texts = texts
        self.selectedText = selectedText
        self.truncated = truncated
    }
}

// MARK: - 稳定编号

/// ref 分配器:同一元素跨快照保持编号;新元素单调递增,**绝不复用**旧编号——
/// 模型若引用上一轮已消失元素的 ref,只会查不到(明确报错),不会悄悄落到别的元素上。
/// 用户指点到的元素被**钉住**(ADR-0019):不在本轮 DFS 里也保号,直到 `unpinAll()`(会话结束)。
public struct RefAllocator<Key: Hashable> {
    private var current: [Key: String] = [:]
    private var pending: [Key: String] = [:]
    private var pinned: [Key: String] = [:]
    private var counter = 0

    public init() {}

    /// 本轮遇到一个元素:已有编号则沿用,否则发新号。
    public mutating func ref(for key: Key) -> String {
        if let existing = pending[key] ?? current[key] ?? pinned[key] {
            pending[key] = existing
            return existing
        }
        counter += 1
        let ref = "e\(counter)"
        pending[key] = ref
        return ref
    }

    /// 钉住一个元素:已有编号沿用,否则发新号;此后跨 commit 保号。
    public mutating func pin(_ key: Key) -> String {
        if let existing = pinned[key] ?? pending[key] ?? current[key] {
            pinned[key] = existing
            return existing
        }
        counter += 1
        let ref = "e\(counter)"
        pinned[key] = ref
        return ref
    }

    /// 会话结束:解除全部钉住(不在屏上的从此查不到;编号照旧不复用)。
    public mutating func unpinAll() {
        pinned = [:]
    }

    /// 本轮结束:只有本轮出现的元素(及钉住的)保留编号。
    public mutating func commit() {
        current = pending
        pending = [:]
    }

    /// 便捷:一轮分配并提交。
    public mutating func refs(for keys: [Key]) -> [String] {
        let refs = keys.map { ref(for: $0) }
        commit()
        return refs
    }
}

// MARK: - 构建(纯逻辑,泛型于树读取器 → 单测用假树)

/// AX 树读取抽象:真实现批量读 AXUIElement;单测喂内存树。
public protocol AXTreeReading {
    associatedtype Node
    func read(_ node: Node) -> (info: AXNodeInfo, children: [Node])
}

/// 预算式 DFS:收可交互元素(编号)与静态文字,绝不让大窗口拖死(节点/元素/文字/墙钟四重预算)。
public struct SnapshotBuilder: Sendable {
    public struct Result<Node> {
        public let elements: [AXSnapshot.Element]
        public let texts: [String]
        /// ref → 原始节点(真实现里是 AXUIElement,工具按 ref 操作它)
        public let handles: [String: Node]
        public let truncated: Bool
    }

    static let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let interactiveRoles: Set<String> = textInputRoles.union([
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXLink",
        "AXMenuItem", "AXMenuBarItem", "AXSlider", "AXDisclosureTriangle", "AXIncrementor", "AXTab",
    ])
    /// 叶子型控件:不进内部(子节点多是自己的标签文字,只会重复)
    static let leafRoles: Set<String> = interactiveRoles.subtracting(["AXMenuBarItem"])
    static let textRoles: Set<String> = ["AXStaticText", "AXHeading"]

    public var nodeBudget: Int
    public var elementBudget: Int
    public var textBudget: Int

    public init(nodeBudget: Int = 1500, elementBudget: Int = 80, textBudget: Int = 3500) {
        self.nodeBudget = nodeBudget
        self.elementBudget = elementBudget
        self.textBudget = textBudget
    }

    /// - Parameters:
    ///   - shouldStop: 墙钟预算(真实现传截止时间判断)
    ///   - ref: 给可交互元素分配编号(nil = 本次快照内顺序 e1…;真实现按元素身份保持稳定)
    public func build<R: AXTreeReading>(
        root: R.Node, reader: R, shouldStop: () -> Bool = { false }, ref: ((R.Node) -> String)? = nil
    ) -> Result<R.Node> {
        var elements: [AXSnapshot.Element] = []
        var handles: [String: R.Node] = [:]
        var texts: [String] = []
        var textSize = 0
        var visited = 0
        var truncated = false
        var window: CGRect?
        var stack: [R.Node] = [root]

        while let node = stack.popLast() {
            guard visited < nodeBudget, !shouldStop() else {
                truncated = true
                break
            }
            visited += 1
            let (info, children) = reader.read(node)
            if window == nil { window = info.frame }

            if Self.isElementCandidate(info, within: window) {
                if elements.count < elementBudget {
                    // 先确认真能成为元素,再分配编号(被过滤的节点不白占号)
                    if Self.element(from: info, ref: "") != nil,
                       case let assigned = ref?(node) ?? "e\(elements.count + 1)",
                       let element = Self.element(from: info, ref: assigned) {
                        elements.append(element)
                        handles[assigned] = node
                        // 长文本框(备忘录正文/邮件草稿)的内容进窗口文字,元素行只放摘要
                        if element.isTextInput, info.value.count > 80, textSize < textBudget {
                            let body = "[\(assigned)] 内容:" + info.value.prefix(textBudget - textSize)
                            texts.append(body)
                            textSize += body.count
                        }
                    }
                } else {
                    truncated = true  // 元素满了:不再收元素,但继续收文字
                }
            } else if let text = Self.text(from: info), texts.last != text, textSize < textBudget {
                texts.append(text)
                textSize += text.count
            }
            // 元素与文字都满了才提前结束
            if elements.count >= elementBudget, textSize >= textBudget {
                truncated = truncated || !stack.isEmpty || !children.isEmpty
                break
            }
            if !Self.leafRoles.contains(info.role) {
                stack.append(contentsOf: children.reversed())  // 逆序压栈 = 正序访问
            }
        }
        let labels = Set(elements.map(\.label))
        return Result(elements: elements, texts: texts.filter { !labels.contains($0) }, handles: handles, truncated: truncated)
    }

    /// 可交互且在窗口可视区内(滚出窗口的不占名额)。
    static func isElementCandidate(_ info: AXNodeInfo, within window: CGRect?) -> Bool {
        guard interactiveRoles.contains(info.role) || info.pressable else { return false }
        if let window, !window.isEmpty, !window.intersects(info.frame) { return false }
        return true
    }

    static func element(from info: AXNodeInfo, ref: String) -> AXSnapshot.Element? {
        let isTextInput = textInputRoles.contains(info.role)
        guard interactiveRoles.contains(info.role) || info.pressable,
              info.enabled, info.frame.width >= 2, info.frame.height >= 2
        else { return nil }
        let label = String(([info.title, info.desc, info.placeholder].first { !$0.isEmpty }
            ?? (isTextInput ? "" : String(info.value.prefix(40)))).prefix(80))  // 网页可点 div 的标签可能是整段消息
        guard !label.isEmpty || isTextInput else { return nil }
        return AXSnapshot.Element(
            ref: ref, role: info.role, label: label, value: isTextInput ? String(info.value.prefix(200)) : "",
            frame: info.frame, focused: info.focused, isTextInput: isTextInput)
    }

    static func text(from info: AXNodeInfo) -> String? {
        guard textRoles.contains(info.role) else { return nil }
        let text = (info.value.isEmpty ? info.title : info.value).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(200))
    }
}
