import Foundation
import RemoteBridgeProto

/// 推送服务的数据源(ADR-0061:RemoteBridge 不依赖任何 Vela 模块,具体实现由组装根适配)。
/// 首条快照问 `recentPushes()`(最近几分钟内推的,给断线重连的补拿);之后新推的经 `onPost` 逐条推。
/// 「取快照」与「登记这条流」在主线程的同一拍里做完,中间不会漏也不会重:登记之前推的在快照里,之后推的经 `onPost`。
@MainActor
public protocol RemotePushSource: AnyObject {
    /// 最近几分钟内推的,按先后(通常为空)
    func recentPushes() -> [Vela_Remote_V1_Push]

    /// 新推了一条叫一次。没有流打开时服务不订阅,不叫
    var onPost: (@MainActor (Vela_Remote_V1_Push) -> Void)? { get set }
}
