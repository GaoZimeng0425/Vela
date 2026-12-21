import RemoteBridgeProto

/// 任务服务的数据源(ADR-0036 第 3.1 节:RemoteBridge 不依赖任何 Vela 模块,看板的卡由组装根折成契约的形状)。
/// 给出此刻全部的卡、停止一件任务、读一步的全文;任一张卡有变经 ``onChange`` 叫一声。
/// 卡给整份(全部步进);流上只带尾部 20 步的截法归 ``RemoteTaskService``。
@MainActor
public protocol RemoteTaskSource: AnyObject {
    /// 此刻全部的卡(没结束的与已结束的),按建卡先后;每张都是整份(全部步进)
    func cards() -> [Vela_Remote_V1_TaskCard]

    /// 任一张卡有变就叫一次。没流打开时服务不订阅,不叫
    var onChange: (@MainActor () -> Void)? { get set }

    /// 停止一件任务(同任务卡上的停止按钮):已发出 / 没有这个任务号 / 已结束
    func stop(taskID: String) -> RemoteTaskStopOutcome

    /// 一步的全文(按任务号与这一步的调用号,从干活 Agent 的会话记录里读;会话记录 id 不出 Mac)
    func stepDetail(taskID: String, callID: String) async -> RemoteTaskStepDetail
}

/// ``RemoteTaskSource/stop(taskID:)`` 的结果
public enum RemoteTaskStopOutcome: Sendable, Equatable {
    /// 已发出,卡随后经流进「已停止」
    case issued
    /// 没有这个任务号
    case noSuchTask
    /// 任务已结束(完成、失败、已停止),停止不了
    case finished
    /// 干活 Agent 还没接上(刚启动、看板还没重放完):停止发不出去,什么都没做
    case notReady
}

/// ``RemoteTaskSource/stepDetail(taskID:callID:)`` 的结果
public enum RemoteTaskStepDetail: Sendable, Equatable {
    /// 取到了:工具结果全文 + 那条回复的用量(缺省 = 没报)
    case found(text: String, usage: Vela_Remote_V1_TokenUsage?)
    /// 没有这个任务号
    case noSuchTask
    /// 这一步不在(没有调用号、不在卡上)或会话记录读不出
    case unavailable
}
