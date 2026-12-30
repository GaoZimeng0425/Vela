import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// 票 B(观察批)单测:环检测/深度与子上限/菜单栏折叠/children 回退链/Chromium 物化等待。
/// 渲染与提示词部分在 SessionTests(pressable 进表、编号稳定语义)。
@Suite("观察批 B", .timeLimit(.minutes(5)))
struct ObservationBatchTests {
    // MARK: - B1 环检测(引用类型假树才能造环;identity = ObjectIdentifier)

    final class RefNode {
        let info: AXNodeInfo
        var children: [RefNode]
        init(_ info: AXNodeInfo, _ children: [RefNode] = []) {
            self.info = info
            self.children = children
        }
    }

    struct RefReader: AXTreeReading {
        func read(_ node: RefNode) -> (info: AXNodeInfo, children: [RefNode]) { (node.info, node.children) }
    }

    private static let identity: @Sendable (RefNode) -> Int = { ObjectIdentifier($0).hashValue }

    private func build(_ root: RefNode, builder: SnapshotBuilder = SnapshotBuilder()) -> SnapshotBuilder.Result<RefNode> {
        builder.build(root: root, reader: RefReader(), identity: Self.identity)
    }

    private static func info(_ role: String, title: String = "") -> AXNodeInfo {
        AXNodeInfo(role: role, title: title, frame: CGRect(x: 0, y: 0, width: 100, height: 30))
    }

    @Test("环:回到祖先的边不再下探,预算不被重复子树吃光,也不误报截断")
    func cycleTerminates() {
        let g1 = RefNode(Self.info("AXGroup"))
        let g2 = RefNode(Self.info("AXGroup"), [RefNode(Self.info("AXButton", title: "发送"))])
        g1.children = [g2]
        g2.children.insert(g1, at: 0) // 环:g2 的子指回祖先 g1

        let result = build(RefNode(Self.info("AXWindow"), [g1]))
        #expect(!result.truncated) // 没有环检测时这里会耗尽 nodeBudget 并误报截断
        #expect(result.cyclesSkipped == 1)
        #expect(result.elements.map(\.label) == ["发送"])
    }

    @Test("DAG 共享子树:同一子节点只采一次")
    func sharedSubtreeDeduplicated() {
        let shared = RefNode(Self.info("AXButton", title: "共享"))
        let a = RefNode(Self.info("AXGroup"), [shared])
        let b = RefNode(Self.info("AXGroup"), [shared])
        let result = build(RefNode(Self.info("AXWindow"), [a, b]))
        #expect(result.elements.count == 1)
        #expect(result.cyclesSkipped == 1)
    }

    @Test("不传 identity = 不检测(值类型假树无环,行为不变)")
    func noIdentityNoDetection() {
        let root = RefNode(Self.info("AXWindow"), [RefNode(Self.info("AXButton", title: "发送"))])
        let result = SnapshotBuilder().build(root: root, reader: RefReader())
        #expect(result.cyclesSkipped == 0)
        #expect(result.elements.map(\.label) == ["发送"])
    }

    // MARK: - B5 深度/子节点上限

    @Test("深度上限:病态深链截断并诚实标注;上限够深则能到")
    func depthCap() {
        // 链:g1 → g2 → … → g30 → 按钮(按钮在第 30 层,根 = 第 0 层)
        var chain = RefNode(Self.info("AXButton", title: "深处的按钮"))
        for depth in stride(from: 30, through: 1, by: -1) {
            chain = RefNode(Self.info("AXGroup\(depth)"), [chain])
        }
        let shallow = build(chain) // 默认 maxDepth=25:到不了第 30 层
        #expect(shallow.elements.isEmpty)
        #expect(shallow.truncated)

        let deep = build(chain, builder: SnapshotBuilder(maxDepth: 32))
        #expect(deep.elements.map(\.label) == ["深处的按钮"])
        #expect(!deep.truncated)
    }

    @Test("子节点上限:单节点子数超额取前缀并标注;不超额则全收")
    func childCap() {
        let many = (0..<10).map { RefNode(Self.info("AXButton", title: "按钮\($0)")) }
        let root = RefNode(Self.info("AXWindow"), many)
        let capped = build(root, builder: SnapshotBuilder(nodeBudget: 100, elementBudget: 100, childCap: 5))
        #expect(capped.elements.count == 5)
        #expect(capped.truncated)

        let full = build(root, builder: SnapshotBuilder(nodeBudget: 100, elementBudget: 100, childCap: 10))
        #expect(full.elements.count == 10)
        #expect(!full.truncated)
    }

    // MARK: - B3 菜单栏折叠

    @Test("菜单栏折叠:未选中的 AXMenuBarItem 截断,选中(菜单已开)才展开;其他角色不受影响")
    func menuBarCollapse() {
        #expect(LiveAXReader.truncatesChildren(role: "AXMenuBarItem", selected: false))
        #expect(!LiveAXReader.truncatesChildren(role: "AXMenuBarItem", selected: true))
        #expect(!LiveAXReader.truncatesChildren(role: "AXButton", selected: false))
    }

    // MARK: - B4 children 回退链

    private let c1: AnyObject = "a" as NSString
    private let c1Duplicate: AnyObject = "a" as NSString // 内容相等 = CFEqual 判同(模拟同一元素的重复挂载)
    private let c2: AnyObject = "b" as NSString

    /// [AnyObject] 没有通用 ==;按 NSString 桥接取回字符串比对
    private func asStrings(_ items: [AnyObject]) -> [String] { items.compactMap { $0 as? String } }

    @Test("回退链:AXVisibleChildren 非空优先")
    func visibleChildrenPreferred() {
        let merged = LiveAXReader.mergedChildren(
            children: [c1] as NSArray, visibleChildren: [c2] as NSArray, rows: nil, contents: nil)
        #expect(asStrings(merged) == ["b"])
    }

    @Test("回退链:AXVisibleChildren 空不算数,落回合并链")
    func emptyVisibleFallsThrough() {
        let merged = LiveAXReader.mergedChildren(
            children: [c1] as NSArray, visibleChildren: [] as NSArray, rows: nil, contents: nil)
        #expect(asStrings(merged) == ["a"])
    }

    @Test("回退链:AXChildren 明确空数组 = 确无子,不得再接 AXRows/AXContents(别把别人的子接上)")
    func emptyChildrenMeansStop() {
        let merged = LiveAXReader.mergedChildren(
            children: [] as NSArray, visibleChildren: nil, rows: [c1] as NSArray, contents: [c2] as NSArray)
        #expect(merged.isEmpty)
    }

    @Test("回退链:Children 缺失时 Rows/Contents 依序合并、CFEqual 去重")
    func mergeAndDedup() {
        let merged = LiveAXReader.mergedChildren(
            children: nil, visibleChildren: nil,
            rows: [c1, c1Duplicate] as NSArray, contents: [c2, c1Duplicate] as NSArray)
        // c1 与 c1Duplicate 判同去重;c2 保留
        #expect(asStrings(merged) == ["a", "b"])
    }

    @Test("回退链:全缺 = 无子")
    func allAbsent() {
        #expect(LiveAXReader.mergedChildren(children: nil, visibleChildren: nil, rows: nil, contents: nil).isEmpty)
    }

    // MARK: - B2 Chromium 物化等待

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func bump() { lock.withLock { value += 1 } }
    }

    @Test("settleLoop:还空就轮询重建,出内容立即停")
    func settleStopsOnContent() async {
        let counter = Counter()
        await AXSnapshotter.settleLoop(
            budget: .seconds(1), poll: .milliseconds(5),
            isEmpty: { counter.count < 2 },
            rebuild: { counter.bump() })
        #expect(counter.count == 2) // 出内容那次就停,不会把预算耗完
    }

    @Test("settleLoop:一直空则耗尽预算退出(有界,不失控)")
    func settleExhaustsBudget() async {
        let counter = Counter()
        await AXSnapshotter.settleLoop(
            budget: .milliseconds(60), poll: .milliseconds(5),
            isEmpty: { true },
            rebuild: { counter.bump() })
        #expect(counter.count >= 2) // 预算内轮询了多次
        #expect(counter.count < 30) // 没有自旋失控
    }

    @Test("Chromium 开关设置器:每 pid 只调一次(primedPIDs 门)")
    func primerRunsOncePerPID() async {
        let counter = Counter()
        let foreign = FrontmostApp(pid: 999_998, localizedName: "幽灵应用", bundleID: "ghost.app")
        let snapshotter = AXSnapshotter(
            frontmost: { foreign },
            reader: { _ in (AXNodeInfo(role: ""), []) },
            chromiumPrimer: { _ in counter.bump(); return true })
        _ = await snapshotter.capture()
        _ = await snapshotter.capture()
        #expect(counter.count == 1)
    }

    @Test("物化等待触发条件:刚 prime 成功且树全空才等;原生 app(set 被拒)/已有内容都不等")
    func settlePredicate() {
        #expect(AXSnapshotter.needsMaterializeSettle(primerSucceeded: true, hasElements: false, hasTexts: false))
        #expect(!AXSnapshotter.needsMaterializeSettle(primerSucceeded: true, hasElements: true, hasTexts: false))
        #expect(!AXSnapshotter.needsMaterializeSettle(primerSucceeded: true, hasElements: false, hasTexts: true))
        #expect(!AXSnapshotter.needsMaterializeSettle(primerSucceeded: false, hasElements: false, hasTexts: false))
    }

    @Test("Chromium 开关设置器:set 被拒(原生 app/启动忙)不记账,下次 capture 重试(评审 P2-3)")
    func primerRetriesAfterRejection() async {
        let counter = Counter()
        let foreign = FrontmostApp(pid: 999_997, localizedName: "忙应用", bundleID: "busy.app")
        let snapshotter = AXSnapshotter(
            frontmost: { foreign },
            reader: { _ in (AXNodeInfo(role: ""), []) },
            chromiumPrimer: { _ in counter.bump(); return false })
        _ = await snapshotter.capture()
        _ = await snapshotter.capture()
        #expect(counter.count == 2) // 被拒不判死:两次 capture 两次 prime
    }

    // MARK: - 批量读属性顺序锁(read() 按下标提取,顺序错 = 静默读错属性;评审 P2-5)

    @Test("LiveAXReader.attributes 顺序锁定:children=9/subrole=10/selected=11/visible=12/rows=13/contents=14/identifier=15")
    func attributeOrderLocked() {
        let attrs = LiveAXReader.attributes
        #expect(attrs.count == 16)
        #expect(attrs[0] == kAXRoleAttribute)
        #expect(attrs[9] == kAXChildrenAttribute)
        #expect(attrs[10] == kAXSubroleAttribute)
        #expect(attrs[11] == kAXSelectedAttribute)
        #expect(attrs[12] == kAXVisibleChildrenAttribute)
        #expect(attrs[13] == kAXRowsAttribute)
        #expect(attrs[14] == kAXContentsAttribute)
        #expect(attrs[15] == kAXIdentifierAttribute) // ADR-0057:指纹重找
    }
}
