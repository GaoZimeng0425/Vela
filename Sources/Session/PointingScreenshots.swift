import Foundation

/// 指点截的区域图(ADR-0019 决策 4,= 用户主动的 look)从手势到观察的最后一跳:
/// 截下来的图不落盘、不进消息事件,放在这里等下一次屏幕观察带上(`Observation.imageJPEG`),取一次即清,
/// 随会话记录的保留规则处理。话没交出去(没听到内容、这一场作废)控制器就不会放进来,槽一直是空的
@MainActor
public final class PointingScreenshots {
    private var pending: Data?

    public init() {}

    /// 话交出去了:这次收音里截的图交给传感器。观察只带得下一张,交最后截的一张,其余的坐标都在「用户指了」里
    public func publish(_ jpeg: Data) { pending = jpeg }

    /// 传感器取:这一次观察带上,取完即清
    public func take() -> Data? {
        let data = pending
        pending = nil
        return data
    }

    /// 清空:话交出去了却没被取走(这句话没引发任何观察——主 Agent 纯文本回复、没派活),别让
    /// 以后不相干的任务把它吃进自己的上下文。下一场收音开始、全部收尾(主 Agent 闲、看板没有在途任务、
    /// 入口交完)时各清一次
    public func clear() { pending = nil }
}
