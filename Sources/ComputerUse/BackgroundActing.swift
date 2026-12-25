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
    /// 焦点是不是密码框(读不到 = false)
    func focusedIsSecure(pid: pid_t) async -> Bool
}

extension BackgroundActing {
    public func focusedIsSecure(pid _: pid_t) async -> Bool { false }
}

/// 什么都走不了(默认:装配层显式给真实现,测试不会碰到别的应用)
public struct NoBackgroundActions: BackgroundActing {
    public init() {}
    public func selectAll(pid: pid_t) async -> ToolResult? { nil }
    public func pressMenuShortcut(_ key: String, pid: pid_t) async -> ToolResult? { nil }
    public func scrollBar(pid: pid_t, at point: CGPoint, dyLines: Double) async -> ToolResult? { nil }
    public func focusedWindowCenter(pid: pid_t) async -> CGPoint? { nil }
}

/// 每个入口都先拦 Vela 自己的进程
public struct LiveBackgroundActions: BackgroundActing {
    private let writer: BackgroundTextWriter
    private let menu: @Sendable (String, pid_t) -> ToolResult?
    private let bar: @Sendable (pid_t, CGPoint, Double) async -> ToolResult?

    public init(writer: BackgroundTextWriter = BackgroundTextWriter()) {
        self.init(writer: writer,
                  menu: { MenuShortcut.press($0, reader: LiveMenuReader(pid: $1)) },
                  bar: { pid, point, dyLines in
                      guard let bar = LiveScrollBar.find(pid: pid, at: point) else { return nil }
                      return await ScrollBarScroll.scroll(bar, dyLines: dyLines)
                  })
    }

    init(writer: BackgroundTextWriter, menu: @escaping @Sendable (String, pid_t) -> ToolResult?,
         bar: @escaping @Sendable (pid_t, CGPoint, Double) async -> ToolResult?) {
        self.writer = writer
        self.menu = menu
        self.bar = bar
    }

    public func selectAll(pid: pid_t) async -> ToolResult? {
        await writer.selectAll(pid: pid)
    }

    public func pressMenuShortcut(_ key: String, pid: pid_t) async -> ToolResult? {
        OwnProcess.owns(pid) ? nil : menu(key, pid)
    }

    public func scrollBar(pid: pid_t, at point: CGPoint, dyLines: Double) async -> ToolResult? {
        OwnProcess.owns(pid) ? nil : await bar(pid, point, dyLines)
    }

    public func focusedIsSecure(pid: pid_t) async -> Bool {
        writer.focusedIsSecure(pid: pid)
    }

    public func focusedWindowCenter(pid: pid_t) async -> CGPoint? {
        guard !OwnProcess.owns(pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        return AXRead.element(app, kAXFocusedWindowAttribute).flatMap(AXRead.frame).map { CGPoint(x: $0.midX, y: $0.midY) }
    }
}
