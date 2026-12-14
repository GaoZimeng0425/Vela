/// 入口交一条事件给 hub 的结果(EventHub.submit):事件源据此分清「已经在日志库里」与「要重发或回报」。
public enum IntakeOutcome: Sendable, Equatable {
    /// 写进日志库了,带盖过章的事件
    case recorded(SubscriberEvent)
    /// 同一来源 + id 早就收过,这次没写(来源重发直接丢弃)
    case duplicate
    /// 没收下:信任边界、声明外类型被拒,或日志库打不开、写不进(没落盘、不占序号,来源可重发)
    case refused

    /// 写进了就是盖过章的事件,否则 nil
    public var recorded: SubscriberEvent? {
        if case .recorded(let event) = self { return event }
        return nil
    }
}
