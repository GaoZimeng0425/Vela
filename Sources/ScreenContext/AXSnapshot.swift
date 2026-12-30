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
    /// kAXIdentifier(开发者标识;ADR-0057 指纹重找用,系统生成的会在存指纹时过滤)
    public var identifier: String
    /// 屏幕坐标(点,左上原点;与 CGEvent 坐标同系)
    public var frame: CGRect
    public var enabled: Bool
    public var focused: Bool
    /// 选中态(菜单项/标签页/列表行;票 D3 进 [eN] 表,B3 起批量读已带)
    public var selected: Bool
    /// 支持 AXPress(网页里可点的 div 常是 AXGroup + AXPress)
    public var pressable: Bool

    public init(
        role: String, title: String = "", desc: String = "", value: String = "", placeholder: String = "",
        identifier: String = "", frame: CGRect = .zero, enabled: Bool = true, focused: Bool = false,
        selected: Bool = false, pressable: Bool = false
    ) {
        self.role = role
        self.title = title
        self.desc = desc
        self.value = value
        self.placeholder = placeholder
        self.identifier = identifier
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.pressable = pressable
    }
}

/// 前台窗口的语义快照:可交互元素(带 ref)+ 窗口文字 + 焦点/选区。
/// ref 跨快照稳定且绝不复用(RefAllocator):元素还在就沿用原号,可跨轮引用;
/// 元素消失后按旧号操作会明确报错(票 B7:提示词同语义,不再宣称每轮重排)。
public struct AXSnapshot: Sendable, Equatable {
    public struct Element: Sendable, Equatable {
        public let ref: String
        public let role: String
        public let label: String
        public let value: String
        public let frame: CGRect
        public let focused: Bool
        /// 选中态(票 D3):菜单项/标签页当前项、列表选中行——模型判断「在哪一项上」的关键状态
        public let selected: Bool
        public let isTextInput: Bool
        /// 票 B6:支持 AXPress 且角色本身看不出可点(网页可点 div=AXGroup 之类)——渲染进 [eN] 表,
        /// 模型一眼知道能不能点(cua treeMarkdown 的 [actions=[press]] 同款广告)。
        public let pressable: Bool

        public init(
            ref: String,
            role: String,
            label: String,
            value: String,
            frame: CGRect,
            focused: Bool,
            isTextInput: Bool,
            selected: Bool = false,
            pressable: Bool = false
        ) {
            self.ref = ref
            self.role = role
            self.label = label
            self.value = value
            self.frame = frame
            self.focused = focused
            self.selected = selected
            self.isTextInput = isTextInput
            self.pressable = pressable
        }

        public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

        /// 票 D3:封闭角色词表——渲染给模型的角色名只有这一套(AXButton → button;各种输入框
        /// 统一 textfield);app 自定义角色(AXWikiEntry 之类)一律归 "other",不再以自由文本
        /// 漏给模型(agent-desktop 封闭词表同思路:跨 app 呈现稳定,屏幕内容也混不进角色位)。
        public static let knownRoles: Set<String> = [
            "window", "sheet", "drawer", "popover", "toolbar", "group", "button", "checkbox",
            "radiobutton", "popupbutton", "menubutton", "link", "menuitem", "menubaritem",
            "menubar", "menu", "slider", "disclosuretriangle", "incrementor", "tab", "tabgroup",
            "textfield", "image", "statictext", "heading", "cell", "row", "column", "table",
            "outline", "list", "scrollarea", "webarea", "splitgroup", "growarea",
        ]

        public static func shortRole(_ role: String) -> String {
            if SnapshotBuilder.textInputRoles.contains(role) { return "textfield" }
            let bare = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
            let name = bare.lowercased()
            return knownRoles.contains(name) ? name : "other"
        }

        /// 给人读的中文角色名(悬停卡的面包屑等界面文案用):与 `displayText` 一样服务界面,
        /// 模型读的仍是 `shortRole` 的英文短名,普通元素行 `[eN] button「登录」` 照旧英文不动。
        /// 归一与 `shortRole` 同一泉源(各种输入框统一「输入框」、词表外一律「其他」),应用级特写「应用」
        public static func chineseRole(_ role: String) -> String {
            if role == "AXApplication" { return "应用" }
            return chineseNames[shortRole(role)] ?? "其他"
        }

        /// `shortRole` 的英文短名 → 中文;只上界面文案,不在模型路径上。
        /// internal:测试要与 `knownRoles` 全覆盖对账(词表加角色忘加译名,面包屑会静默落「其他」)
        static let chineseNames: [String: String] = [
            "window": "窗口", "sheet": "表单", "drawer": "抽屉", "popover": "弹出窗口",
            "toolbar": "工具栏", "group": "分组", "button": "按钮", "checkbox": "复选框",
            "radiobutton": "单选按钮", "popupbutton": "弹出按钮", "menubutton": "菜单按钮",
            "link": "链接", "menuitem": "菜单项", "menubaritem": "菜单栏项", "menubar": "菜单栏",
            "menu": "菜单", "slider": "滑块", "disclosuretriangle": "展开三角", "incrementor": "步进器",
            "tab": "标签页", "tabgroup": "标签页组", "textfield": "输入框", "image": "图片",
            "statictext": "文字", "heading": "标题", "cell": "单元格", "row": "行", "column": "列",
            "table": "表格", "outline": "大纲", "list": "列表", "scrollarea": "滚动区",
            "webarea": "网页区", "splitgroup": "分栏", "growarea": "缩放角",
        ]

        /// 给人读的一句话:应用级写「应用「名」」、窗口级写「窗口「标题」」,其余写 `shortRole`「标签」。
        /// `shortRole` 的词表里应用级落成 "other"、窗口级落成英文 "window",这里特写成中文口径。
        /// 用这一句的五处:悬停卡、屏上记号胶囊、钉住的 summary(click / type_text 的回执与
        /// 远端 proto 经它显示)、屏幕观察的元素表行(ScreenSensor.line,钉住的元素每次快照都并进表)、
        /// 「用户指了」的应用/窗口级行措辞(手写同形)。ADR-0050
        public static func displayText(role: String, label: String, appName: String) -> String {
            switch role {
            case "AXApplication": return "应用「\(appName)」"
            case "AXWindow": return "窗口「\(label)」"
            default: return "\(shortRole(role))「\(label)」"
            }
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
    /// 被观察应用的进程(干活 Agent 据此记下这件任务的目标);nil = 不知道(无前台、前台是自己、旧调用方)
    public let pid: pid_t?

    public init(
        appName: String, bundleID: String = "", windowTitle: String = "", elements: [Element] = [],
        texts: [String] = [], selectedText: String = "", truncated: Bool = false, pid: pid_t? = nil
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.elements = elements
        self.texts = texts
        self.selectedText = selectedText
        self.truncated = truncated
        self.pid = pid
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

    /// 解除一个元素的钉住(钉它的那批收尾了):不在屏上的从此查不到;编号照旧不复用
    public mutating func unpin(of key: Key) {
        pinned.removeValue(forKey: key)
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

/// 预算式 DFS:收可交互元素(编号)与静态文字,绝不让大窗口拖死
/// (节点/元素/文字/墙钟/深度/单节点子数六重预算 + 环检测)。
public struct SnapshotBuilder: Sendable {
    public struct Result<Node> {
        public let elements: [AXSnapshot.Element]
        public let texts: [String]
        /// ref → 原始节点(真实现里是 AXUIElement,工具按 ref 操作它)
        public let handles: [String: Node]
        public let truncated: Bool
        /// 票 B1:因身份重复被跳过的节点数(AX 树有环与 DAG 共享子树;agent-desktop traversal.rs 同款身份集合)
        public let cyclesSkipped: Int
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
    /// 票 B5:最大深度(根 = 0);更深的节点不再读,标记 truncated(cua 默认 25,Peekaboo 12)。
    /// 实际先到的往往是墙钟/节点预算,这道只拦病态深链。
    public var maxDepth: Int
    /// 票 B5:单节点子节点上限(agent-desktop 分页 128/页);超出取前缀,标记 truncated。
    public var childCap: Int

    public init(
        nodeBudget: Int = 1500, elementBudget: Int = 80, textBudget: Int = 3500,
        maxDepth: Int = 25, childCap: Int = 128
    ) {
        self.nodeBudget = nodeBudget
        self.elementBudget = elementBudget
        self.textBudget = textBudget
        self.maxDepth = maxDepth
        self.childCap = childCap
    }

    /// - Parameters:
    ///   - shouldStop: 墙钟预算(真实现传截止时间判断)
    ///   - ref: 给可交互元素分配编号(nil = 本次快照内顺序 e1…;真实现按元素身份保持稳定)
    ///   - identity: 节点身份(票 B1 环检测;nil = 不检测——值类型假树无环)。
    ///     同一元素可能以不同的 CF 包装对象从不同父节点出现,身份判定必须与 CFEqual 同源
    ///     (真实现传 CFHash;agent-desktop 用指针集合,等价物)
    public func build<R: AXTreeReading>(
        root: R.Node, reader: R, shouldStop: () -> Bool = { false },
        ref: ((R.Node) -> String)? = nil, identity: ((R.Node) -> Int)? = nil
    ) -> Result<R.Node> {
        var elements: [AXSnapshot.Element] = []
        var handles: [String: R.Node] = [:]
        var texts: [String] = []
        var textSize = 0
        var visited = 0
        var cyclesSkipped = 0
        var truncated = false
        var window: CGRect?
        var seen: Set<Int> = []
        var stack: [(node: R.Node, depth: Int)] = [(root, 0)]

        while let (node, depth) = stack.popLast() {
            // 票 B1:身份重复(环回边/共享子树)直接跳过——没有它,环会把预算耗在重复子树上,
            // 大窗口的真内容被静默挤掉
            if let id = identity?(node) {
                if seen.contains(id) {
                    cyclesSkipped += 1
                    continue
                }
                seen.insert(id)
            }
            // 票 B5:病态深链在此截断
            if depth > maxDepth {
                truncated = true
                continue
            }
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
                    truncated = true // 元素满了:不再收元素,但继续收文字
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
                if children.count > childCap { truncated = true } // 票 B5:超子上限,诚实标注
                stack.append(contentsOf: children.prefix(childCap).reversed().map { ($0, depth + 1) }) // 逆序压栈 = 正序访问
            }
        }
        let labels = Set(elements.map(\.label))
        return Result(
            elements: elements, texts: texts.filter { !labels.contains($0) }, handles: handles,
            truncated: truncated, cyclesSkipped: cyclesSkipped)
    }

    /// 票 D1:定向查询——不渲染整树,DFS 只留命中(标签/提示/值 contains,大小写不敏感),
    /// 与整窗快照共用同一套预算与护栏(节点/墙钟/深度/子上限/环检测/叶子不进)。
    /// 命中元素照样经 `ref` 分得**稳定编号**(与快照同源:同元素同号),模型拿到即可
    /// click(ref:)/type_text(ocu query 的「搜而不是看全表」+ Vela 稳定 ref 的加成)。
    /// 不做窗口可视区裁剪:滚出可视区/后台窗口里的元素 AXPress 依然有效,搜索要找到它们。
    public func search<R: AXTreeReading>(
        root: R.Node, reader: R, query: String,
        shouldStop: () -> Bool = { false },
        ref: (R.Node) -> String,
        identity: ((R.Node) -> Int)? = nil,
        maxResults: Int = 10
    ) -> Result<R.Node> {
        let needle = query.lowercased()
        var elements: [AXSnapshot.Element] = []
        var handles: [String: R.Node] = [:]
        var visited = 0
        var cyclesSkipped = 0
        var truncated = false
        var seen: Set<Int> = []
        var stack: [(node: R.Node, depth: Int)] = [(root, 0)]

        while let (node, depth) = stack.popLast() {
            if elements.count >= maxResults {
                truncated = true // 收满即停:可能还有,如实标注
                break
            }
            if let id = identity?(node) {
                if seen.contains(id) { cyclesSkipped += 1; continue }
                seen.insert(id)
            }
            if depth > maxDepth { truncated = true; continue }
            guard visited < nodeBudget, !shouldStop() else { truncated = true; break }
            visited += 1
            let (info, children) = reader.read(node)
            if [info.title, info.desc, info.placeholder, info.value]
                .contains(where: { $0.lowercased().contains(needle) }),
               // 与 build 同款预验:先确认真能成为元素再占号(禁用/太小/无标签不白占号,评审 P2-1)
               Self.element(from: info, ref: "") != nil,
               let element = Self.element(from: info, ref: ref(node)) {
                elements.append(element)
                handles[element.ref] = node
            }
            if !Self.leafRoles.contains(info.role) {
                if children.count > childCap { truncated = true }
                stack.append(contentsOf: children.prefix(childCap).reversed().map { ($0, depth + 1) })
            }
        }
        return Result(elements: elements, texts: [], handles: handles, truncated: truncated, cyclesSkipped: cyclesSkipped)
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
                ?? (isTextInput ? "" : String(info.value.prefix(40)))).prefix(80)) // 网页可点 div 的标签可能是整段消息
        guard !label.isEmpty || isTextInput else { return nil }
        return AXSnapshot.Element(
            ref: ref, role: info.role, label: label, value: isTextInput ? String(info.value.prefix(200)) : "",
            frame: info.frame, focused: info.focused, isTextInput: isTextInput,
            selected: info.selected, pressable: info.pressable)
    }

    static func text(from info: AXNodeInfo) -> String? {
        guard textRoles.contains(info.role) else { return nil }
        let text = (info.value.isEmpty ? info.title : info.value).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(200))
    }
}
