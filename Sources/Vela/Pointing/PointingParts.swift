import AppKit
import ScreenContext
import Session

/// 屏上留的记号(ADR-0019 P2):第几处指点、什么手势、认出了什么。会话结束清空;
/// 手势一做完先放一个 `target` 为 nil 的,认出元素后再换上
struct PointingMarker {
    let ordinal: Int
    let gesture: PointingGesture
    let target: PointedElement?
}

/// 覆盖窗 + 工具栏合起来:会话期浮在屏上、收手势的那一面。真实现是 `PointingSurface`;
/// 控制器(`PointingController`)只认这个协议,测试用假件
@MainActor
protocol PointingSurfacing: AnyObject {
    /// 手势做完才报(Esc、会话结束作废的不报)
    var onGesture: (@MainActor (PointingGesture) -> Void)? { get set }
    /// 按下、开始做一个手势:控制器据此记下「正在做」,做完之前工具栏不换工具
    var onGestureBegan: (@MainActor () -> Void)? { get set }
    /// 点了工具栏上的一个工具
    var onToolbarTap: (@MainActor (PointingTool) -> Void)? { get set }
    /// 收音开始:浮出——覆盖窗每块屏一层(全穿透)、工具栏在状态浮窗旁
    func begin()
    /// 收音结束:卸下装填、收起、清笔迹与记号
    func end()
    /// 装填变了:nil = 鼠标全穿透;有工具 = 覆盖窗接管鼠标、指针变样,工具栏上那个亮着
    func setLoaded(_ tool: PointingTool?)
    /// 放上、或换掉这个序号的记号
    func show(marker: PointingMarker)
    /// 作废正在做的手势(不报)
    func cancelGesture()
}

/// 工具键(ADR-0019 第 3 条):按下、松开各报一次;只在 Agent 收音期间响应
@MainActor
protocol PointingKeySourcing: AnyObject {
    var onDown: (@MainActor (PointingTool) -> Void)? { get set }
    var onUp: (@MainActor (PointingTool) -> Void)? { get set }
    func install()
    func setActive(_ active: Bool)
}
