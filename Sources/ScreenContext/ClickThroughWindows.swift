import CoreGraphics
import Foundation

/// 自家那些「对点击不存在」的窗口——指点的覆盖窗(ADR-0019 P2):收音期间每块屏一层,
/// 平时全穿透,装填时也只在人正指点的片刻接管鼠标。查「这个点上盖着谁家的窗口」
/// (坐标点击定向、语义点击)要越过它们,否则收音期间在跑的干活 Agent 会以为每个点
/// 都被自家窗口挡住了。系统窗口清单看不出一个窗口穿不穿透,所以自己记一份。
/// 覆盖窗建好、收走时各报一次;查询在后台线程,加锁
public enum ClickThroughWindows {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var ids: Set<CGWindowID> = []

    /// 换成现在这一批
    public static func replace(with windowIDs: Set<CGWindowID>) {
        lock.withLock { ids = windowIDs }
    }

    /// 现在在册的
    public static var current: Set<CGWindowID> {
        lock.withLock { ids }
    }
}
