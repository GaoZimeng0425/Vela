import AppKit

/// 全局鼠标监视的注入口(ADR-0057 评审必须修):覆盖窗在 `floating − 1`,主菜单栏(24)与弹出菜单(101)
/// 压在它上面——指针在菜单上时鼠标事件全被菜单窗口收走,覆盖窗的 tracking area 一条 `mouseMoved`
/// 都收不到,悬停读链没有入口,「发现指针在菜单上 → 提层级」永远触发不了。
/// 装填选择器期间挂一份全局监视喂同一入口。`install` 装 handler、返回令牌(nil = 系统没装上);
/// `remove` 拆。测试给假件记账,产品默认接 `NSEvent` 全局监视
struct GlobalMouseWatching {
    /// 装(装填选择器时调一次);handler 收 AppKit 全局坐标(底左原点)的鼠标位置,已在主线程。
    /// 回 nil = 没装上(调用方不记令牌,下一次装填再试)
    var install: @MainActor (_ handler: @escaping @MainActor @Sendable (CGPoint) -> Void) -> Any?
    /// 拆(卸装填的每条路径;拿令牌拆,重复拆安全由调用方置 nil 保证)
    var remove: @MainActor (_ token: Any) -> Void

    /// 系统实现:全局监视只收**别的应用**里的事件、不截留(Vela 自己窗口上的事件照旧走
    /// 覆盖窗的 tracking area,两条路喂同一个入口);回调在主线程,仍投一次主线程隔离。
    /// 全局监视的事件没有窗口,`locationInWindow` 返回的就是全局屏幕坐标(AppKit,底左原点),
    /// 与覆盖窗 `mouseMoved` 那一路的终点(`convertPoint(toScreen:)`)同一坐标系
    static let live = GlobalMouseWatching(
        install: { handler in
            NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { event in
                let location = event.locationInWindow
                Task { @MainActor in handler(location) }
            }
        },
        remove: { NSEvent.removeMonitor($0) })
}
