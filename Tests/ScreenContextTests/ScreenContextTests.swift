import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// ScreenContext:类型与采集协议的纯逻辑(真采集走 HITL;AX/SCK 真实现不可单测)。
@Suite("ScreenContext", .timeLimit(.minutes(1)))
struct ScreenContextTests {
    @Test("ContextPack 值语义与坐标契约文档字段齐备")
    func packSemantics() {
        let a = ContextPack(frontmostApp: "微信", frontmostBundleID: "com.tencent.xinWeChat",
                            windowTitle: "聊天", screenshotJPEG: Data([1]), capturedAt: 100)
        let b = ContextPack(frontmostApp: "微信", frontmostBundleID: "com.tencent.xinWeChat",
                            windowTitle: "聊天", screenshotJPEG: Data([1]), capturedAt: 100)
        #expect(a == b)
        let minimal = ContextPack(frontmostApp: "X")
        #expect(minimal.frontmostBundleID == "")
        #expect(minimal.screenshotJPEG == nil)
    }

    @Test("Noop 采集器返回预置包(降级/测试装配)")
    @MainActor
    func noopCapturer() async {
        let pack = ContextPack(frontmostApp: "测试", windowTitle: "标题")
        let captured = await NoopContextCapturer(pack: pack).capture()
        #expect(captured == pack)
    }
}

/// 快照构建纯逻辑:假 AX 树(值类型节点)驱动 SnapshotBuilder。
@Suite("SnapshotBuilder", .timeLimit(.minutes(1)))
struct SnapshotBuilderTests {
    /// 内存里的 AX 树节点。
    struct FakeNode {
        var info: AXNodeInfo
        var children: [FakeNode] = []
        var id: String
    }

    struct FakeReader: AXTreeReading {
        func read(_ node: FakeNode) -> (info: AXNodeInfo, children: [FakeNode]) { (node.info, node.children) }
    }

    private static func node(
        _ id: String, _ role: String, title: String = "", desc: String = "", value: String = "",
        placeholder: String = "", focused: Bool = false, enabled: Bool = true, pressable: Bool = false,
        frame: CGRect = CGRect(x: 10, y: 20, width: 100, height: 30),
        children: [FakeNode] = []
    ) -> FakeNode {
        FakeNode(info: AXNodeInfo(role: role, title: title, desc: desc, value: value, placeholder: placeholder,
                                  frame: frame, enabled: enabled, focused: focused, pressable: pressable),
                 children: children, id: id)
    }

    private func build(_ root: FakeNode, builder: SnapshotBuilder = SnapshotBuilder()) -> SnapshotBuilder.Result<FakeNode> {
        builder.build(root: root, reader: FakeReader())
    }

    @Test("可交互元素按 DFS 顺序编号 e1…;标签取 title → description → placeholder")
    func refsAndLabels() {
        let tree = Self.node("win", "AXWindow", children: [
            Self.node("b1", "AXButton", title: "发送"),
            Self.node("g", "AXGroup", children: [
                Self.node("t1", "AXTextField", placeholder: "搜索"),
                Self.node("b2", "AXButton", desc: "关闭"),
            ]),
        ])
        let result = build(tree)
        #expect(result.elements.map(\.ref) == ["e1", "e2", "e3"])
        #expect(result.elements.map(\.label) == ["发送", "搜索", "关闭"])
        #expect(result.handles["e2"]?.id == "t1")
        #expect(result.elements[1].isTextInput)
    }

    @Test("过滤:无标签按钮、禁用、零尺寸都不进清单;无标签输入框保留")
    func filtering() {
        let tree = Self.node("win", "AXWindow", children: [
            Self.node("b0", "AXButton"),                                   // 无标签
            Self.node("b1", "AXButton", title: "灰的", enabled: false),     // 禁用
            Self.node("b2", "AXButton", title: "隐形", frame: .zero),       // 零尺寸
            Self.node("t0", "AXTextArea"),                                  // 无标签输入框:保留
        ])
        let result = build(tree)
        #expect(result.elements.map(\.ref) == ["e1"])
        #expect(result.handles["e1"]?.id == "t0")
    }

    @Test("可按的 group(网页可点 div)算可交互;不进按钮内部(避免标签文字重复)")
    func pressableGroupsAndNoDescentIntoButtons() {
        let tree = Self.node("win", "AXWindow", children: [
            Self.node("b", "AXButton", title: "确定", children: [Self.node("s", "AXStaticText", value: "确定")]),
            Self.node("g", "AXGroup", title: "卡片", pressable: true),
        ])
        let result = build(tree)
        #expect(result.elements.map(\.label) == ["确定", "卡片"])
        #expect(result.texts.isEmpty)
    }

    @Test("窗口文字:静态文本收集、连续去重、与元素标签重复的跳过")
    func texts() {
        let tree = Self.node("win", "AXWindow", children: [
            Self.node("s1", "AXStaticText", value: "你好"),
            Self.node("s2", "AXStaticText", value: "你好"),
            Self.node("s3", "AXStaticText", value: "发送"),
            Self.node("b", "AXButton", title: "发送"),
            Self.node("h", "AXHeading", title: "标题"),
        ])
        #expect(build(tree).texts == ["你好", "标题"])
    }

    @Test("焦点元素标记;值随元素带出")
    func focusAndValue() {
        let tree = Self.node("win", "AXWindow", children: [
            Self.node("t", "AXTextField", title: "收件人", value: "张三", focused: true),
        ])
        let element = build(tree).elements[0]
        #expect(element.focused)
        #expect(element.value == "张三")
        #expect(element.center == CGPoint(x: 60, y: 35))
    }

    @Test("预算:元素数/节点数超限即停并标记 truncated")
    func budgets() {
        let many = (0..<10).map { Self.node("b\($0)", "AXButton", title: "按钮\($0)") }
        let tree = Self.node("win", "AXWindow", children: many)
        let byElements = build(tree, builder: SnapshotBuilder(nodeBudget: 100, elementBudget: 3))
        #expect(byElements.elements.count == 3)
        #expect(byElements.truncated)

        let byNodes = build(tree, builder: SnapshotBuilder(nodeBudget: 4, elementBudget: 100))
        #expect(byNodes.elements.count == 3)  // 窗口本身占一个节点
        #expect(byNodes.truncated)

        #expect(!build(tree).truncated)
    }

    @Test("元素预算满了仍继续收窗口文字(评审 M2:90 个导航链接不该吃掉正文)")
    func textsSurviveElementBudget() {
        let links = (0..<5).map { Self.node("l\($0)", "AXLink", title: "导航\($0)") }
        let tree = Self.node("win", "AXWindow", children: links + [Self.node("s", "AXStaticText", value: "正文第一段")])
        let result = build(tree, builder: SnapshotBuilder(nodeBudget: 100, elementBudget: 2))
        #expect(result.elements.count == 2)
        #expect(result.truncated)
        #expect(result.texts == ["正文第一段"])
    }

    @Test("窗口外(滚出可视区)的元素不占名额")
    func offscreenSkipped() {
        let window = CGRect(x: 0, y: 0, width: 800, height: 600)
        let tree = Self.node("win", "AXWindow", frame: window, children: [
            Self.node("in", "AXButton", title: "可见", frame: CGRect(x: 10, y: 10, width: 50, height: 20)),
            Self.node("out", "AXButton", title: "滚走了", frame: CGRect(x: 10, y: 5000, width: 50, height: 20)),
        ])
        #expect(build(tree).elements.map(\.label) == ["可见"])
    }

    @Test("长输入框/文本区的内容进窗口文字(总结备忘录/邮件草稿用)")
    func longTextInputValueBecomesText() {
        let body = String(repeating: "备忘内容", count: 50)
        let tree = Self.node("win", "AXWindow", children: [Self.node("t", "AXTextArea", value: body)])
        let result = build(tree)
        #expect(result.elements.count == 1)
        #expect(result.texts.first?.hasPrefix("[e1] 内容:") == true)
        #expect(result.texts.first?.contains(body) == true)
    }

    @Test("ref 由调用方分配(真实现按元素身份保持稳定编号)")
    func customRefs() {
        let tree = Self.node("win", "AXWindow", children: [Self.node("b", "AXButton", title: "x")])
        let result = SnapshotBuilder().build(root: tree, reader: FakeReader(), ref: { "e\($0.id.count + 40)" })
        #expect(result.elements.map(\.ref) == ["e41"])
        #expect(result.handles["e41"]?.id == "b")
    }

    @Test("截止条件(墙钟预算)触发即停")
    func deadline() {
        let tree = Self.node("win", "AXWindow", children: [Self.node("b", "AXButton", title: "x")])
        let result = SnapshotBuilder().build(root: tree, reader: FakeReader(), shouldStop: { true })
        #expect(result.elements.isEmpty)
        #expect(result.truncated)
    }

    @Test("RefAllocator:同一元素跨快照保持编号;新元素单调递增,绝不复用旧编号(评审 M4:旧 ref 不能悄悄指向别的元素)")
    func refAllocator() {
        var allocator = RefAllocator<String>()
        #expect(allocator.refs(for: ["a", "b"]) == ["e1", "e2"])
        #expect(allocator.refs(for: ["b", "c"]) == ["e2", "e3"])   // b 保号,c 新号
        #expect(allocator.refs(for: ["a"]) == ["e4"])              // a 消失过一轮:不复活旧号
    }

    @Test("角色短名:AXButton → button,输入类统一 textfield")
    func shortRoles() {
        #expect(AXSnapshot.Element.shortRole("AXButton") == "button")
        #expect(AXSnapshot.Element.shortRole("AXTextArea") == "textfield")
        #expect(AXSnapshot.Element.shortRole("AXSearchField") == "textfield")
        #expect(AXSnapshot.Element.shortRole("AXMenuItem") == "menuitem")
    }
}
