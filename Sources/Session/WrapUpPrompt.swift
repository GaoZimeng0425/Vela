import AgentCore
import Foundation

/// 收尾一问(ADR-0026 第 6 节),挂在「一轮收尾」:到墙(`.stepLimit`)与原地打转(`.stuck`)时,
/// 往请求尾部加一句固定指令、再发一次不带工具的请求,让模型按固定四段写「已完成、进行到、还剩、卡在哪」。
/// 输出被截断(`.truncated`)、模型自己收口(`.modelDone`)、步边界上挂钩收的口(`.hook`)不发。
/// 结局不变(到墙仍是失败);收尾请求自己出错时循环退回原来的行为。指令记成 perStep,进请求戳,可复原;
/// 一轮里循环只答应一次,这个挂钩不用自己记
public struct WrapUpPrompt: Sendable {
    /// 收尾那一句固定指令(ADR-0026 第 6 节里用户拍板的四段)
    public static let instruction = "已到步数上限,或连着几步的调用都没有执行。不要再调用工具,请按四段写明现在的进展:已完成、进行到、还剩、卡在哪。"

    @discardableResult
    public init(on events: LoopEvents) {
        events.on("收尾一问") { (event: TurnWillEnd) -> TurnEndDecision in
            switch event.reason {
            case .stepLimit, .stuck:
                return .onceMore(tail: TailAddition(perStep: [Self.instruction]))
            case .truncated, .modelDone, .hook:
                return .noOpinion
            }
        }
    }
}
