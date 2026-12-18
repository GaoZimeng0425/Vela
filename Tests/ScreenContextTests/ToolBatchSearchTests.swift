import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// 票 D(工具面批)ScreenContext 侧:定向查询 DFS / 封闭角色词表 / 选中态进元素。
@Suite("工具面批 D:搜索与词表", .timeLimit(.minutes(1)))
struct ToolBatchSearchTests {
    // 假树(与 SnapshotBuilderTests 同款)
    struct FakeNode {
        var info: AXNodeInfo
        var children: [FakeNode] = []
    }
    struct FakeReader: AXTreeReading {
        func read(_ node: FakeNode) -> (info: AXNodeInfo, children: [FakeNode]) { (node.info, node.children) }
    }
    final class RefNode {
        let info: AXNodeInfo
        var children: [RefNode]
        init(_ info: AXNodeInfo, _ children: [RefNode] = []) { self.info = info; self.children = children }
    }
    struct RefReader: AXTreeReading {
        func read(_ node: RefNode) -> (info: AXNodeInfo, children: [RefNode]) { (node.info, node.children) }
    }

    private static func node(
        _ role: String, _ title: String = "", value: String = "", selected: Bool = false,
        frame: CGRect = CGRect(x: 10, y: 20, width: 100, height: 30), children: [FakeNode] = []
    ) -> FakeNode {
        FakeNode(info: AXNodeInfo(role: role, title: title, value: value, frame: frame, selected: selected), children: children)
    }

    // MARK: - D1 定向查询

    @Test("搜索:按标签/值命中,命中走稳定 ref;文本不匹配的不进结果")
    func searchMatches() {
        let tree = Self.node("AXWindow", children: [
            Self.node("AXButton", "发送"),
            Self.node("AXButton", "取消"),
            Self.node("AXTextField", "收件人", value: "张三@example.com"),
            Self.node("AXGroup", "卡片"),
        ])

        // 搜索「发送」:只命中按钮
        let sendHit = SnapshotBuilder().search(root: tree, reader: FakeReader(), query: "发送", ref: { _ in "e9" })
        #expect(sendHit.elements.map(\.label) == ["发送"])
        #expect(sendHit.handles["e9"] != nil)
        #expect(!sendHit.truncated)

        // 搜索「张三」:值也搜得到(输入框里的内容)
        let zhang = SnapshotBuilder().search(root: tree, reader: FakeReader(), query: "张三", ref: { _ in "e1" })
        #expect(zhang.elements.map(\.role) == ["AXTextField"])
    }

    @Test("搜索:大小写不敏感;命不中返回空;禁用候选不算命中")
    func searchEdgeCases() {
        let disabled = FakeNode(info: AXNodeInfo(
            role: "AXButton", title: "目标", frame: CGRect(x: 0, y: 0, width: 10, height: 10), enabled: false))
        let tree = Self.node("AXWindow", children: [
            Self.node("AXButton", "Save Draft"),
            disabled,  // 名字命中但不可操作:不进结果(与 [eN] 表同一套候选过滤)
        ])
        let hit = SnapshotBuilder().search(root: tree, reader: FakeReader(), query: "draft", ref: { _ in "e1" })
        #expect(hit.elements.map(\.label) == ["Save Draft"])

        let none = SnapshotBuilder().search(root: tree, reader: FakeReader(), query: "目标", ref: { _ in "e1" })
        #expect(none.elements.isEmpty && !none.truncated)  // 禁用的那个不算命中
    }

    @Test("搜索:收满 maxResults 即停并诚实标注截断")
    func searchMaxResults() {
        let tree = Self.node("AXWindow", children: (0..<20).map { Self.node("AXButton", "按钮\($0)号") })
        let result = SnapshotBuilder().search(root: tree, reader: FakeReader(), query: "按钮", ref: { _ in "e1" }, maxResults: 5)
        #expect(result.elements.count == 5)
        #expect(result.truncated)  // 可能还有,如实说
    }

    @Test("搜索:环不炸(身份集合生效),预算与整窗快照同套护栏")
    func searchHandlesCycles() {
        let g1 = RefNode(AXNodeInfo(role: "AXGroup"))
        let g2 = RefNode(AXNodeInfo(role: "AXGroup"), [RefNode(AXNodeInfo(role: "AXButton", title: "发送", frame: CGRect(x: 0, y: 0, width: 10, height: 10)))])
        g1.children = [g2]
        g2.children.insert(g1, at: 0)
        let identity: @Sendable (RefNode) -> Int = { ObjectIdentifier($0).hashValue }
        let result = SnapshotBuilder().search(
            root: RefNode(AXNodeInfo(role: "AXWindow"), [g1]), reader: RefReader(),
            query: "发送", ref: { _ in "e1" }, identity: identity)
        #expect(result.elements.map(\.label) == ["发送"])
        #expect(!result.truncated)
        #expect(result.cyclesSkipped == 1)
    }

    // MARK: - D3 封闭角色词表 + 选中态

    @Test("词表:已知角色照译,输入类归 textfield,app 自定义角色归 other(不再自由文本外漏)")
    func closedVocabulary() {
        #expect(AXSnapshot.Element.shortRole("AXButton") == "button")
        #expect(AXSnapshot.Element.shortRole("AXMenuBarItem") == "menubaritem")
        #expect(AXSnapshot.Element.shortRole("AXSearchField") == "textfield")
        #expect(AXSnapshot.Element.shortRole("AXComboBox") == "textfield")
        #expect(AXSnapshot.Element.shortRole("AXWikiEntry") == "other")
        #expect(AXSnapshot.Element.shortRole("AX纯自造角色") == "other")
    }

    @Test("搜索句柄换表保活(评审 P0-1):mergedTable 保住钉住与搜索命中;同键捕获优先")
    func searchedHandlesSurviveTableSwap() {
        func handle(_ id: String) -> AXElementHandle {
            AXElementHandle(element: AXUIElementCreateSystemWide(), pid: 1, summary: id, isTextInput: false)
        }
        let pinned = ["e7": PinnedEntry(handle: handle("pinned"), role: "AXButton", label: "钉住")]
        let searched = ["e81": handle("searched")]

        // 空捕获(下一轮快照没带上它们):钉住 + 搜索命中都还活着——P0-1 的核心承诺
        let merged = AXSnapshotter.mergedTable(captured: [:], pinned: pinned, searched: searched)
        #expect(Set(merged.keys) == ["e81", "e7"])

        // 同键(元素本轮也在快照里):捕获的新句柄优先(summary 当身份标记)
        let both = AXSnapshotter.mergedTable(
            captured: ["e1": handle("captured")], pinned: [:],
            searched: ["e1": handle("searched"), "e81": handle("searched")])
        #expect(Set(both.keys) == ["e1", "e81"])
        #expect(both["e1"]?.summary == "captured")
    }

    @Test("选中态:AXNodeInfo.selected 随元素带出(菜单项/标签页当前项的状态位)")
    func selectedCarriedThrough() {
        let tree = Self.node("AXWindow", children: [
            Self.node("AXTab", "常规"),
            Self.node("AXTab", "高级", selected: true),
        ])
        let result = SnapshotBuilder().build(root: tree, reader: FakeReader())
        #expect(result.elements.map(\.selected) == [false, true])
    }
}
