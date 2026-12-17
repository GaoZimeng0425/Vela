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

    /// 快捷指令出错时给人看的说法:快捷指令自己的错误用它的说明,其余用系统的描述
    fileprivate func describe(_ error: Error) -> String {
        (error as? ShortcutsError)?.description ?? error.localizedDescription
    }
}
