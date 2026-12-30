import AppKit
import ScreenContext
import Session

/// 屏上留的记号(ADR-0019 P2):第几处指点、什么手势、认出了什么、属于哪一批。
/// 批收尾时按归属清;手势一做完先放一个 `target` 为 nil 的,认出元素后再换上
struct PointingMarker {
    let owner: UInt64
    let ordinal: Int
    let gesture: PointingGesture
    let target: PointedElement?
    /// 记号的落点(屏幕点;nil = 用手势的代表点):框选(ADR-0057 决定 2)一个手势钉多处,
    /// 每处记号锚在各元素框右下角(截图同款,胶囊不盖元素),不叠在一处
    var anchor: CGPoint?
}

/// 覆盖窗 + 工具栏合起来:有批在收指向时浮在屏上、收手势的那一面。真实现是 `PointingSurface`;
/// 控制器(`PointingController`)只认这个协议,测试用假件
@MainActor
protocol PointingSurfacing: AnyObject {
    /// 手势做完才报(Esc、批收尾作废的不报)
    var onGesture: (@MainActor (PointingGesture) -> Void)? { get set }
    /// 按下、开始做一个手势:控制器据此记下「正在做」,做完之前工具栏不换工具
    var onGestureBegan: (@MainActor () -> Void)? { get set }
    /// 点了工具栏上的一个工具
    var onToolbarTap: (@MainActor (PointingTool) -> Void)? { get set }
    /// 点了胶囊的关闭钮(对话窗口那路;组装方经控制器转回去关胶囊、收窗)
    var onCapsuleClose: (@MainActor () -> Void)? { get set }
    /// 点了某处记号右上角的 x(ADR-0049 第三轮真机反馈,两路都有):转给控制器撤这一处
    var onMarkerRemove: (@MainActor (_ owner: UInt64, _ ordinal: Int) -> Void)? { get set }
    /// 开一批:覆盖窗每块屏一层恒建(照现有规则清屏上的记号与笔迹);选项定工具栏浮不浮、浮在谁旁
    func begin(_ options: PointingBatchOptions)
    /// 同一批接手装填态(ADR-0049):不动覆盖窗(记号与笔迹都是这一批的),只把工具栏挪到这一批的锚旁
    func retakeArm(_ options: PointingBatchOptions)
    /// 一批收尾:清它这一批的记号与笔迹,别的批的不动
    func end(owner: UInt64)
    /// 收起工具栏(装填态随批收走,或对话窗口那路关了胶囊;工具键由控制器直接管)
    func endToolbar()
    /// 全收:覆盖窗收走、工具栏收起(最后一批结束、屏上无残留时)
    func endAll()
    /// 装填变了:nil = 鼠标全穿透;有工具 = 覆盖窗接管鼠标、指针变样,工具栏上那个亮着
    func setLoaded(_ tool: PointingTool?)
    /// 放上、或换掉这个序号的记号
    func show(marker: PointingMarker)
    /// 撤掉这个序号的记号与它的笔迹(指向块的 x)
    func remove(_ ordinal: Int)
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
