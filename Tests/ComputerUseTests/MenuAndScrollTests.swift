import AgentCore
@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import ComputerUse

/// 菜单快捷键与滚动条(假菜单树、假滚动条)
@Suite("后台菜单与滚动", .timeLimit(.minutes(5)))
struct MenuAndScrollTests {
    struct Item: Sendable {
        var title = ""
        var char: String?
        var modifiers = 0
        var enabled = true
        var children: [Item] = []
    }

    struct Menus: MenuReading {
        let bar: [Item]
        func menuBarItems() -> [Item] { bar }
        func children(of item: Item) -> [Item] { item.children }
        func key(of item: Item) -> MenuKey { MenuKey(character: item.char, modifiers: item.modifiers) }
        func isEnabled(_ item: Item) -> Bool { item.enabled }
        func title(of item: Item) -> String { item.title }
        func press(_ item: Item) -> AXError { .success }
    }

    private let menus = Menus(bar: [
        Item(title: "苹果", children: [Item(title: "苹果里的", char: "C")]),
        Item(title: "编辑", children: [
            Item(title: "停用的", char: "V", enabled: false),
            Item(title: "拷贝", char: "C"),
            Item(title: "另一种拷贝", char: "C", modifiers: 1),
        ]),
    ])

    @Test("按修饰键对上可用的那一项;跳过苹果菜单与停用项")
    func shortcuts() {
        #expect(MenuShortcut.press("cmd+c", reader: menus)?.detail.contains("「拷贝」") == true)
        #expect(MenuShortcut.press("cmd+shift+c", reader: menus)?.detail.contains("另一种拷贝") == true)
        #expect(MenuShortcut.press("cmd+v", reader: menus) == nil)
        #expect(MenuShortcut.press("ctrl+c", reader: menus) == nil)
        #expect(MenuShortcut.press("cmd+enter", reader: menus) == nil)
    }

    final class Bar: ScrollBarAccessing, @unchecked Sendable {
        var position: Double
        var movable = true
        /// 设完之后再读这么多次才看得见(应用异步刷新)
        var lateReads = 0
        private var pending: Double?
        init(_ position: Double) { self.position = position }
        func value() -> Double? {
            if let late = pending {
                if lateReads == 0 {
                    position = late
                    pending = nil
                } else {
                    lateReads -= 1
                }
            }
            return position
        }

        func setValue(_ value: Double) {
            guard movable else { return }
            if lateReads > 0 { pending = value } else { position = value }
        }

        func heights() -> (visible: Double, content: Double)? { (100, 260) }
    }

    @Test("按行数换算并读回;到头说出来;设了没动交给滚轮")
    func scrollBar() async {
        let bar = Bar(0.5)
        #expect(await ScrollBarScroll.scroll(bar, dyLines: -3)?.effect == .confirmed)
        #expect(abs(bar.position - 0.8) < 0.0001)
        #expect(await ScrollBarScroll.scroll(Bar(0), dyLines: 3)?.detail.contains("到顶") == true)
        #expect(await ScrollBarScroll.scroll(Bar(1), dyLines: -3)?.detail.contains("到底") == true)
        let stuck = Bar(0.5)
        stuck.movable = false
        #expect(await ScrollBarScroll.scroll(stuck, dyLines: -3) == nil)
    }

    @Test("设了值慢半拍才动:等得到,不当成没动(否则会再补一次滚轮)")
    func scrollBarLate() async {
        let bar = Bar(0.5)
        bar.lateReads = 3
        #expect(await ScrollBarScroll.scroll(bar, dyLines: -3)?.effect == .confirmed)
    }
}
