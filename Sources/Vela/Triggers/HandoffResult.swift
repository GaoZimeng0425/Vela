/// 入口把一条事件交给 hub 的结果(定时、Webhook 两个入口用;组装根把 hub 的结果翻成它):
/// 收下与重复都算「这个点 / 这次投递已经在日志库里」,拒收(日志库写不进、被拒)要重试或回报对方。
enum HandoffResult: Sendable, Equatable {
    /// 写进日志库了
    case accepted
    /// 同一个来源 + id 早就收过(这次没写)
    case duplicate
    /// 没收下(日志库写不进、信任边界或声明外类型被拒)
    case refused
}
