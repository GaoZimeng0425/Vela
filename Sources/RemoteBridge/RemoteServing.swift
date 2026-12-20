import Foundation

/// 手机遥控的 Mac 端对外的控制面:组装根与「手机」页只认这个协议,不碰 gRPC、NIO。
/// 实现是 `RemoteBridge`;设置页的测试用假件
@MainActor
public protocol RemoteServing: AnyObject {
    /// 现在的状态
    var status: RemoteStatus { get }

    /// 状态变了叫一次(主线程)。设上的时候状态可能已经是现在的样子,要显示就自己先读一遍 `status`
    var onStatusChange: (@MainActor (RemoteStatus) -> Void)? { get set }

    /// 打开 / 关掉监听。幂等:重复打开、重复关掉都不出错。
    /// 打开后本机这会儿没有可连的地址、或端口被占,状态是 `.blocked(原因)`,网络一变会再试
    func setListening(_ listening: Bool) async

    /// 换令牌:生成新的写盘,旧的配对全部作废;正在监听就带着新令牌重起服务端。写不了盘就抛
    func rotateToken() async throws

    /// 配对码:监听着才有;没在监听是 nil
    func pairingCode() -> RemotePairingCode?
}
