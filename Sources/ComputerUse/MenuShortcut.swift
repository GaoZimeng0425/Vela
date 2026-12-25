import AgentCore
@preconcurrency import ApplicationServices
import Foundation

/// 菜单项上登记的快捷键
struct MenuKey: Equatable {
    /// AXMenuItemCmdChar
    let character: String?
    /// AXMenuItemCmdModifiers:0 = 只有 ⌘;1 = ⇧,2 = ⌥,4 = ⌃,8 = 不带 ⌘
    let modifiers: Int
}

/// 菜单树读取(单测给假树)
protocol MenuReading: Sendable {
    associatedtype Item: Sendable
    /// 菜单栏上的项,第一个是苹果菜单
    func menuBarItems() -> [Item]
    func children(of item: Item) -> [Item]
    func key(of item: Item) -> MenuKey
    func isEnabled(_ item: Item) -> Bool
    func title(of item: Item) -> String
    func press(_ item: Item) -> AXError
}

/// 后台应用收不到发给菜单的按键:带 ⌘ 的组合改成按下菜单里同一个快捷键的那一项
enum MenuShortcut {
    static let itemBudget = 600
    static let timeBudget: Duration = .milliseconds(600)

    /// 菜单里要对上的键:只认带 ⌘、主键是字母或数字的;其余 = nil
    static func wanted(_ key: String) -> MenuKey? {
        guard let chord = KeyChord.parse(key), chord.modifiers.contains(.command), !chord.modifiers.contains(.function),
              let code = chord.mainKeyCode,
              let character = KeyChord.letterKeys.first(where: { $0.value == code })?.key
              ?? KeyChord.digitKeys.first(where: { $0.value == code })?.key
        else { return nil }
        let mask = (chord.modifiers.contains(.shift) ? 1 : 0) | (chord.modifiers.contains(.option) ? 2 : 0)
            | (chord.modifiers.contains(.control) ? 4 : 0)
        return MenuKey(character: String(character).uppercased(), modifiers: mask)
    }

    /// 找到对得上且可用的项就按下;没找到(含预算用尽)= nil,调用方接着走定向按键
    static func press<R: MenuReading>(_ key: String, reader: R) -> ToolResult? {
        guard let wanted = wanted(key), let item = find(wanted, reader: reader) else { return nil }
        let title = reader.title(of: item)
        switch reader.press(item) {
        case .success:
            return ToolResult(effect: .delivered, detail: "已在后台按下菜单项「\(title)」(\(key))")
        default:
            // 动作消息已经发出,结果说不准:不再换别的办法补一次
            return ToolResult(effect: .uncertain, detail: "已触发菜单项「\(title)」(\(key)),应用没给出确定结果,请看下一轮观察确认")
        }
    }

    private static func find<R: MenuReading>(_ wanted: MenuKey, reader: R) -> R.Item? {
        let deadline = ContinuousClock.now + timeBudget
        var stack = Array(reader.menuBarItems().dropFirst().reversed())
        var visited = 0
        while let item = stack.popLast(), visited < itemBudget, ContinuousClock.now < deadline {
            visited += 1
            let found = reader.key(of: item)
            if found.character?.uppercased() == wanted.character, found.modifiers == wanted.modifiers, reader.isEnabled(item) {
                return item
            }
            stack.append(contentsOf: reader.children(of: item).reversed())
        }
        return nil
    }
}

/// 某一点是不是落在应用自己的菜单项上:系统菜单栏是一扇窗口,状态图标也在上面,只能按菜单项的位置认
public enum AppMenuBar {
    /// 读不到菜单栏、读不到位置都算不在
    public static func contains(pid: pid_t, point: CGPoint) -> Bool {
        let frames = LiveMenuReader(pid: pid).menuBarItems().map { item in
            AXUIElementSetMessagingTimeout(item.element, 0.2)
            return AXRead.frame(item.element)
        }
        return hit(point, frames: frames)
    }

    /// 纯函数:frames 是菜单栏各项的位置,第一个是苹果菜单,不算应用自己的(与 MenuShortcut 一致)
    public static func hit(_ point: CGPoint, frames: [CGRect?]) -> Bool {
        frames.dropFirst().contains { $0?.contains(point) == true }
    }
}

struct LiveMenuReader: MenuReading {
    struct Item: @unchecked Sendable { let element: AXUIElement }

    let pid: pid_t

    func menuBarItems() -> [Item] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let bar = AXRead.element(app, kAXMenuBarAttribute) else { return [] }
        return AXRead.elements(bar, kAXChildrenAttribute).map(Item.init)
    }

    func children(of item: Item) -> [Item] { AXRead.elements(item.element, kAXChildrenAttribute).map(Item.init) }

    func key(of item: Item) -> MenuKey {
        AXUIElementSetMessagingTimeout(item.element, 0.2)
        return MenuKey(character: AXRead.value(item.element, kAXMenuItemCmdCharAttribute) as? String,
                       modifiers: (AXRead.value(item.element, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue ?? 0)
    }

    func isEnabled(_ item: Item) -> Bool { (AXRead.value(item.element, kAXEnabledAttribute) as? NSNumber)?.boolValue ?? false }
    func title(of item: Item) -> String { AXRead.value(item.element, kAXTitleAttribute) as? String ?? "" }

    func press(_ item: Item) -> AXError {
        AXUIElementSetMessagingTimeout(item.element, 1.0)
        return AXUIElementPerformAction(item.element, kAXPressAction as CFString)
    }
}
