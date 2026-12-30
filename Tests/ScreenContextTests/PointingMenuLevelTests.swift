import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// 菜单级窗口的判定(ADR-0057 决定 1,窗口服务层级口径照 Loupe 收窄到两级):
/// 纯函数喂合成清单,不查真窗口。取链放宽只发生在选择器那两处(悬停读链与点一下钉),
/// 坐标点击等其余调用方的「不越过浮动层」守卫原样保留
@Suite("PointingMenuLevel", .timeLimit(.minutes(1)))
struct PointingMenuLevelTests {
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private let point = CGPoint(x: 100, y: 100)

    /// 一条窗口清单记录(盖住 (0,0)–(1000,800)),数值照系统的写法给 NSNumber
    private func window(pid: pid_t, number: UInt32, layer: Int) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowAlpha as String: 1.0,
            kCGWindowBounds as String: NSDictionary(dictionary: CGRect(x: 0, y: 0, width: 1000, height: 800).dictionaryRepresentation),
            kCGWindowNumber as String: NSNumber(value: number),
            kCGWindowLayer as String: layer,
        ]
    }

    /// 他应用的一个普通窗口(层 0),垫在底下
    private func normalUnder(pid: pid_t = 999) -> [[String: Any]] {
        [window(pid: pid, number: 7, layer: 0)]
    }

    // MARK: 选择器的取链放宽(allowMenu)

    @Test("放宽只认两级:主菜单栏 24 与弹出菜单 101 都回 pid;状态项 25 与 tooltip 200 仍不认")
    func allowMenuOnlyTwoLevels() {
        for menuLayer in [24, 101] {
            #expect(LivePointHitTest.topmostForeignPID(at: point, in: normalUnder(), selfWindowBlocks: false,
                                                       clickThrough: [], allowMenu: true) == 999) // 垫底对照:普通窗口照认
            let withMenu = [window(pid: 888, number: 9, layer: menuLayer)] + normalUnder()
            #expect(LivePointHitTest.topmostForeignPID(at: point, in: withMenu, selfWindowBlocks: false,
                                                       clickThrough: [], allowMenu: true) == 888)
        }
        // 不在放宽名单里的浮动层照旧拦住:状态项 25、tooltip 200、Dock 一样
        for upperLayer in [25, 200, 20, 254] {
            let withUpper = [window(pid: 888, number: 9, layer: upperLayer)] + normalUnder()
            #expect(LivePointHitTest.topmostForeignPID(at: point, in: withUpper, selfWindowBlocks: false,
                                                       clickThrough: [], allowMenu: true) == nil)
        }
    }

    @Test("守卫原样保留:不带 allowMenu(坐标点击等其余调用方)时菜单级照旧回 nil")
    func guardWithoutAllowMenuUnchanged() {
        let withMenu = [window(pid: 888, number: 9, layer: 101)] + normalUnder()
        #expect(LivePointHitTest.topmostForeignPID(at: point, in: withMenu, selfWindowBlocks: false, clickThrough: []) == nil)
        #expect(LivePointHitTest.topmostForeignPID(at: point, in: withMenu, selfWindowBlocks: true, clickThrough: []) == nil)
        // 坐标点击那条路(selfWindowBlocks)在菜单之上垫着自家的窗也照旧 nil
        let overlay = window(pid: selfPID, number: 42, layer: 3)
        #expect(LivePointHitTest.topmostForeignPID(at: point, in: [overlay] + withMenu,
                                                   selfWindowBlocks: true, clickThrough: [42]) == nil)
    }

    // MARK: 菜单级判定(悬停读链带回的标记)

    @Test("topmostIsMenuWindow:最上层是 24 或 101 才算菜单级;普通窗口、状态项、tooltip、没有窗口都不算")
    func topmostIsMenuWindowPure() {
        for menuLayer in [24, 101] {
            let withMenu = [window(pid: 888, number: 9, layer: menuLayer)] + normalUnder()
            #expect(LivePointHitTest.topmostIsMenuWindow(at: point, in: withMenu, clickThrough: []))
        }
        #expect(!LivePointHitTest.topmostIsMenuWindow(at: point, in: normalUnder(), clickThrough: []))
        for upperLayer in [25, 200] {
            #expect(!LivePointHitTest.topmostIsMenuWindow(
                at: point, in: [window(pid: 888, number: 9, layer: upperLayer)] + normalUnder(), clickThrough: []),
            "层 \(upperLayer)")
        }
        #expect(!LivePointHitTest.topmostIsMenuWindow(at: point, in: [], clickThrough: []))
        // 自家的窗口(覆盖层)越过之后看到的才是别人的
        let overlay = window(pid: selfPID, number: 42, layer: 3)
        let underMenu = [overlay, window(pid: 888, number: 9, layer: 101)]
        #expect(LivePointHitTest.topmostIsMenuWindow(at: point, in: underMenu, clickThrough: []))
    }

    // MARK: 链带回的标记(假树)

    /// 内存树(与 PointingTests 的 FakeTree 同款):id → (节点信息, 父节点 id)
    private final class FakeTree: PointTreeReading {
        let nodes: [String: (info: PointNodeInfo, parent: String?)]
        init(_ nodes: [String: (info: PointNodeInfo, parent: String?)]) { self.nodes = nodes }
        func role(_ node: String) -> String? { nodes[node]?.info.role }
        func info(_ node: String) -> PointNodeInfo? { nodes[node]?.info }
        func parent(_ node: String) -> String? { nodes[node]?.parent }
    }

    @Test("链带回「最上层是菜单」:topmostIsMenu 传 true 进链,false 缺省;链的其余字段不受影响")
    func chainCarriesTopmostIsMenu() {
        let tree = FakeTree([
            "item": (PointNodeInfo(role: "AXMenuItem", label: "拷贝"), "menu"),
            "menu": (PointNodeInfo(role: "AXMenu"), "app"),
            "app": (PointNodeInfo(role: "AXApplication"), nil),
        ])
        let frames = ["item": CGRect(x: 0, y: 0, width: 40, height: 20)]
        let found = PointResolver.chain(
            from: "item", appName: "备忘录", windowFrame: nil, reader: tree,
            frame: { frames[$0] }, title: { _, _ in "" }, appRoot: { nil }, same: { $0 == $1 })
        #expect(found?.chain.topmostIsMenu == false) // 缺省:普通窗口的链不带标记
        #expect(found?.chain.roles == ["AXMenuItem", "AXMenu", "AXApplication"])
        let menuFound = PointResolver.chain(
            from: "item", appName: "备忘录", windowFrame: nil, reader: tree,
            frame: { frames[$0] }, title: { _, _ in "" }, appRoot: { nil }, same: { $0 == $1 },
            topmostIsMenu: true)
        #expect(menuFound?.chain.topmostIsMenu == true)
        #expect(menuFound?.chain.roles == found?.chain.roles) // 标记只进标记位,不动链
    }
}
