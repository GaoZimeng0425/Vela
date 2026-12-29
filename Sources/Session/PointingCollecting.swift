import Foundation

/// 这一批的工具栏浮在哪一旁(ADR-0019 工具栏、ADR-0049 真机反馈):工具栏跟装填态走,
/// 装填态归哪一批,就浮在那一批的锚旁
public enum PointingToolbarAnchor: Sendable, Equatable {
    /// 按住说话那路:状态浮窗的玻璃卡旁
    case statusPanel
    /// 对话窗口那路:对话窗口的输入卡片旁
    case chatWindow
}

/// 一批待发的指向的选项:谁要收指向谁开批(ADR-0019 的收音那路,与对话窗口那路共用一套)。
/// `owner` 是这批的归属标识:单调发号、绝不复用,同时是查找落表的合法性凭证(钉住表按它记归属)
public struct PointingBatchOptions: Sendable {
    /// 归属标识;同时是查找落表的合法性凭证
    public let owner: UInt64
    /// true = 浮工具栏(两路都浮,ADR-0049 真机反馈);false = 不浮
    public let showsToolbar: Bool
    /// true = 启用工具键(只有按住说话那路;对话窗口那路不抢 ⌃⌥ 加数字)
    public let enablesToolKeys: Bool
    /// 工具栏浮在哪一旁(浮工具栏的批才有意义)
    public let toolbarAnchor: PointingToolbarAnchor

    public init(owner: UInt64, showsToolbar: Bool, enablesToolKeys: Bool,
                toolbarAnchor: PointingToolbarAnchor = .statusPanel) {
        self.owner = owner
        self.showsToolbar = showsToolbar
        self.enablesToolKeys = enablesToolKeys
        self.toolbarAnchor = toolbarAnchor
    }

    /// 按住说话那路:浮工具栏、启用工具键,浮在状态浮窗旁
    public static func voice(owner: UInt64) -> PointingBatchOptions {
        .init(owner: owner, showsToolbar: true, enablesToolKeys: true, toolbarAnchor: .statusPanel)
    }

    /// 对话窗口那路:浮工具栏(2026-12-29 用户定),工具键不启用,浮在对话窗口旁
    public static func draft(owner: UInt64) -> PointingBatchOptions {
        .init(owner: owner, showsToolbar: true, enablesToolKeys: false, toolbarAnchor: .chatWindow)
    }
}

/// 一批待发的指向(ADR-0019):谁要收指向谁开批、交出、作废;手势做完只攒着,不随做随交。
/// 话级对齐——交出时整批按先后给出。这批钉住的元素,交出去之前归实现管:
/// 交出去了由 `settle(owner:handedOver: true)` 移交,没交出去当场放掉。
/// 实现是应用层(`PointingController`:覆盖窗、工具栏、工具键);收指向的那一路只认这个协议
@MainActor
public protocol PointingCollecting: AnyObject {
    /// 开一批:浮不浮工具栏、启不启用工具键看选项;同一时刻至多一个装填态,后开的批接手它
    func begin(_ options: PointingBatchOptions) async

    /// 交出指定的一批:卸装填(仅当装填态正归这一批)、在途的查找各带预算等它们做完,
    /// 按先后交出这批攒下的全部指点(按住说话那路用返回值)
    func finish(owner: UInt64) async -> [PointingInput]

    /// 作废指定的一批:在飞的手势与查找作废、钉住的元素当场放掉、这批的记号清掉;别的批不动
    func cancel(owner: UInt64) async

    /// `finish` 之后这一批的指点有没有随话交出去。交出去了:钉住的元素按归属移交(钉到这件事做完);
    /// 没交出去(没听到内容、取选区时被打断):钉住的元素当场放掉
    func settle(owner: UInt64, handedOver: Bool) async

    /// 每一处指向的查找落定后报一次,带这一处在这批里的序号(屏上记号的那个数;
    /// 按住说话那路不订阅它,继续用 `finish(owner:)` 的返回值);作废的批、已收走的批不报
    var onPointed: (@MainActor (_ owner: UInt64, _ order: Int, _ input: PointingInput) -> Void)? { get set }
}
