import AgentCore
@preconcurrency import ApplicationServices
import Foundation

/// 不经键鼠事件的后台动作(经 AX 直接作用于目标应用);经协议注入,工具可测。
/// 返回 nil = 这条路走不了、什么都没做,调用方接着试下一条
public protocol BackgroundActing: Sendable {
    func selectAll(pid: pid_t) async -> ToolResult?
    /// 带 ⌘ 的组合:按下菜单里同一个快捷键的那一项
    func pressMenuShortcut(_ key: String, pid: pid_t) async -> ToolResult?
    /// 设该点所在滚动区的竖向滚动条
    func scrollBar(pid: pid_t, at point: CGPoint, dyLines: Double) async -> ToolResult?
    /// 应用焦点窗口的中心(滚动没给位置时用)
    func focusedWindowCenter(pid: pid_t) async -> CGPoint?
}

/// 什么都走不了(默认:装配层显式给真实现,测试不会碰到别的应用)
public struct NoBackgroundActions: BackgroundActing {
    public init() {}
    public func selectAll(pid: pid_t) async -> ToolResult? { nil }
    public func pressMenuShortcut(_ key: String, pid: pid_t) async -> ToolResult? { nil }
    public func scrollBar(pid: pid_t, at point: CGPoint, dyLines: Double) async -> ToolResult? { nil }
    public func focusedWindowCenter(pid: pid_t) async -> CGPoint? { nil }
}

public struct LiveBackgroundActions: BackgroundActing {
    private let writer: BackgroundTextWriter

    public init(writer: BackgroundTextWriter = BackgroundTextWriter()) {
        self.writer = writer
    }

    public func selectAll(pid: pid_t) async -> ToolResult? {
        await writer.selectAll(pid: pid)
    }

    public func pressMenuShortcut(_ key: String, pid: pid_t) async -> ToolResult? {
        MenuShortcut.press(key, reader: LiveMenuReader(pid: pid))
    }

    public func scrollBar(pid: pid_t, at point: CGPoint, dyLines: Double) async -> ToolResult? {
        guard let bar = LiveScrollBar.find(pid: pid, at: point) else { return nil }
        return await ScrollBarScroll.scroll(bar, dyLines: dyLines)
    }

    public func focusedWindowCenter(pid: pid_t) async -> CGPoint? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        return AXRead.element(app, kAXFocusedWindowAttribute).flatMap(AXRead.frame).map { CGPoint(x: $0.midX, y: $0.midY) }
    }
}
