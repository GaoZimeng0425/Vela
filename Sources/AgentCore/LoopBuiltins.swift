import Foundation

// 循环的内置挂钩(ADR-0028 第 6 节「AgentCore 的内置挂钩」):循环自己的默认行为,同别的功能一样挂上去

// MARK: - 内置挂钩

/// 把「会画一段尾部」的能力(`RuntimeContextProviding`)包成挂在步边界上的挂钩(ADR-0028 第 3 节):
/// 每步现画一次;画成空串,这一步不带
public struct TailHook {
    /// 这段话怎么记(ADR-0028 第 4 节)
    public enum Keeping: Sendable {
        /// 每步都会变的:记在请求戳里,每次请求都记(状态块这一类)
        case perStep
        /// 不常变的:记进请求配置,变了才重记一条(记忆目录这一类)
        case steady
    }

    @discardableResult
    public init(_ hook: String, keeping: Keeping, _ source: any RuntimeContextProviding, on events: LoopEvents) {
        events.on(hook) { (event: StepBoundary) -> StepDecision in
            guard !event.last else { return .noOpinion }  // 最后一问不发请求,不用现画
            let text = await source.render()
            guard !text.isEmpty else { return .noOpinion }
            let tail = switch keeping {
            case .perStep: TailAddition(perStep: [text])
            case .steady: TailAddition(steady: [text])
            }
            return StepDecision(tail: tail)
        }
    }
}

/// 空转识别(ADR-0026 第 8 节),挂在步边界上。这一版只认「连着被拦」一种信号:连着 `AgentLoop.stuckStepLimit` 步,
/// 这一步的调用都没有真的执行,就收口、结局 `stuck`(ADR-0024 4.4 第 8 条;2026-12-17 从循环里挪进来,行为不变)。
/// 读进用户的话就从零重数——纠正了方向,给新做法机会。同参数重复、连续失败两种信号等 ADR-0026 第 3、4 步补
public final class SpinDetection: Sendable {
    private let count = Counter()

    @discardableResult
    public init(_ events: LoopEvents) {
        events.on("空转识别") { [count] (_: RunDidStart) in count.reset() }
        events.on("空转识别") { [count] (event: InputDidArrive) -> AddedEntries in
            count.reset()
            return .noOpinion
        }
        events.on("空转识别") { [count] (event: StepBoundary) -> StepDecision in
            // 先数上一步、判收不收口,再管这一步要读的插话:挪进来之前,数在每一步的末尾就数完了,
            // 第 3 步执行期间到的插话读不到(下一个步边界还没到就收口了)——这里先后相同
            let stuck = count.advance(event.previous) >= AgentLoop.stuckStepLimit
            if event.hasSteer { count.reset() }
            return stuck ? .end(TurnEnding(stuck: true, reason: "连着 \(AgentLoop.stuckStepLimit) 步调用都被拦下、没有执行")) : .noOpinion
        }
    }

    /// 连着几步没有真的执行;带锁,实例长住时并发的调用也数得对
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var refused = 0

        func reset() { lock.withLock { refused = 0 } }

        /// 数上一步(上一步没有调用就不数):有执行归零,没有就加一;交回现在的数。
        /// 只有真的送进了执行器、效果又不是被拦的才算执行过
        func advance(_ step: [CallOutcome]?) -> Int {
            lock.withLock {
                if let step, !step.isEmpty {
                    let ran = step.contains { $0.delivered && $0.result.effect != .refused }
                    refused = ran ? 0 : refused + 1
                }
                return refused
            }
        }
    }
}
