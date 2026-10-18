import ApplicationServices
import Foundation

/// AX 走读(全仓唯一;评审⑥收敛)。预算式遍历,绝不让大窗口把 token 撑爆。
public enum AXTextReader {
    /// 前台窗口标题(读不到空串)。
    public static func focusedWindowTitle(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let focused = window
        else { return "" }
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return title as? String ?? ""
    }

    /// 指定进程前台窗口的可见文本(深度/广度受限,预算内截断)。
    public static func windowText(pid: pid_t, budget: Int) -> String {
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let focused = window
        else { return "" }
        var collected = ""
        collectText(from: focused as! AXUIElement, budget: budget, into: &collected)
        return collected
    }

    /// 深度/广度受限遍历:文本元素收值,超预算即停(Peekaboo 教训:AX 批量读要设预算)。
    private static func collectText(from element: AXUIElement, budget: Int, into output: inout String) {
        guard output.count < budget else { return }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        let roleName = role as? String ?? ""
        if roleName == "AXStaticText" || roleName == "AXTextArea" || roleName == "AXTextField" {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
               let text = value as? String, !text.isEmpty {
                output += text + "\n"
            }
        }
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement]
        else { return }
        for kid in kids.prefix(60) {  // 每层最多 60 个子节点
            collectText(from: kid, budget: budget, into: &output)
            if output.count >= budget { return }
        }
    }
}
