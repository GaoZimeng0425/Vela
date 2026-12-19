import Foundation

/// Agent 收音期间的指点(ADR-0019 P2):收音开始时开、结束时收,给出这句话带的全处指点。
/// 话级对齐——整句配这一场的全部指点,所以手势做完只攒着,不随做随交。
/// 这一场的指点钉住的元素,交出去之前归实现管:交出去了由 `settle(handedOver: true)` 移交,没交出去当场放掉。
/// 实现是应用层(`PointingController`:覆盖窗、工具栏、工具键);收音这一段只认这个协议
@MainActor
public protocol PointingCollecting: AnyObject {
    /// 收音开始:浮出工具栏,工具键开始响应
    func begin() async

    /// 收音结束:卸下装填、收起;在途的查找各带预算,等它们做完,交出这句话带的全部指点(按先后)
    func finish() async -> [PointingInput]

    /// 这一场作废或被抢占:卸下装填、收起,攒下的指点不要了(钉住的元素当场放掉)
    func cancel() async

    /// `finish` 之后这一场的指点有没有随这句话交出去。交出去了:钉住的元素归组装层管(钉到这件事做完);
    /// 没交出去(没听到内容、取选区时被打断):钉住的元素当场放掉,不留到下一场
    func settle(handedOver: Bool) async
}
