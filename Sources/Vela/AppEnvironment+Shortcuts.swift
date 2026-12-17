import Foundation
import ShortcutsBridge

/// 菜单里的快捷指令(从 AppEnvironment.swift 原样搬出,本体控制在 500 行内)
extension AppEnvironment {
    // MARK: - 快捷指令

    func refreshShortcuts() async {
        do {
            shortcutNames = try await shortcuts.listNames()
        } catch {
            shortcutNames = []
            shortcutResult = "快捷指令加载失败:\(describe(error))"
        }
    }

    func runShortcut(_ name: String) async {
        shortcutResult = "正在运行「\(name)」…"
        do {
            let started = Date()
            let output = try await shortcuts.run(name: name, input: nil)
            let seconds = Int(Date().timeIntervalSince(started))
            shortcutResult = output.isEmpty
                ? "「\(name)」完成(\(seconds)s)"
                : "「\(name)」完成(\(seconds)s):\(output.prefix(60))"
        } catch {
            shortcutResult = "「\(name)」失败:\(describe(error))"
        }
    }

    /// 事件地基的问题(加载路由表、日志库写不进、节点处理出错等):记日志并用状态浮窗提示
    fileprivate func describe(_ error: Error) -> String {
        (error as? ShortcutsError)?.description ?? error.localizedDescription
    }
}
