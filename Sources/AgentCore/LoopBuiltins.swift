import Foundation

// 循环的内置挂钩(ADR-0028 第 6 节「AgentCore 的内置挂钩」):循环自己的默认行为,同别的功能一样挂上去——
// 请求尾部的包装(`TailHook`)、空转识别(`SpinDetection`)、一步多调用的规则(`CallRule`)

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
            guard !event.last else { return .noOpinion } // 最后一问不发请求,不用现画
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

/// 一步多调用的规则(ADR-0026 第 7 节),挂在调用编排上。按模型给的顺序:遇到第一个要看最新屏幕的调用(电脑动作),
/// 执行它,后面的不执行,回「未执行:一步只做一个会改屏幕的动作」;排在它前面的照常执行。
/// 不用看最新屏幕的调用里,声明了能同时跑的与同组的一起跑(`runTogether`,循环最多让 `AgentLoop.concurrentCallLimit` 个同时),
/// 其余的挨个执行。一个失败不拦其余的。
/// 普通命令(`run_script`,认不出会动界面的)的声明虽是要看最新屏幕,这里不算会改屏幕的动作,几条按顺序挨个执行(2026-12-24)。
/// 但命令可能改了屏幕(如 `open -a`),所以排了命令之后,这一步不再做会改屏幕的动作:它与它后面的都不执行。
/// 排着的命令还没轮到时收到插话,剩下的命令不执行(挂在「调用执行前」):让模型先读到那句话再决定。
/// 这一步里有调用因用户先说的话让了路(没挂卡,ADR-0060:卡挂出来后不再因新话撤下),后面还没执行的调用不分哪种一律不执行
/// (2026-12-24)——用户说的可能是「别弄了」;一起跑、已经开跑的不管
/// 工具的声明取自事件带来的目录声明,目录里没有的按默认(要看、不能并行)。
/// 注册要排在空转识别后面:空转识别先拦下同参数重复的调用,前面定下的这里不再改
public struct CallRule {
    /// 排在会改屏幕的动作后面的调用回喂的话
    static let afterScreenAction = "未执行:一步只做一个会改屏幕的动作"
    /// 前面排了命令、轮到会改屏幕的动作时回喂的话
    static let afterCommand = "未执行:同一步里前面排了命令,屏幕可能变了——看过最新屏幕再做这个动作"
    /// 排着的命令轮到之前收到插话时回喂的话
    static let afterSteer = "未执行:刚收到新的话,先看过再决定要不要跑这条命令"

    /// 这一步里有没有调用让了路
    private final class Withdrawal: @unchecked Sendable {
        private let lock = NSLock()
        private var happened = false
        var inThisStep: Bool {
            get { lock.withLock { happened } }
            set { lock.withLock { happened = newValue } }
        }
    }

    @discardableResult
    public init(_ events: LoopEvents) {
        let withdrawal = Withdrawal()
        events.on("调用规则") { (event: ResultWillRecord) -> ResultEdit in
            if event.result.isApprovalWithdrawn { withdrawal.inThisStep = true }
            return .noOpinion
        }
        events.on("调用规则") { (event: PlanCalls) -> CallPlan in
            withdrawal.inThisStep = false
            var verdicts: [Int: CallVerdict] = [:]
            var screenAction = false
            var ranCommand = false
            for index in event.calls.indices {
                let declaration = event.declaration(at: index)
                if screenAction {
                    verdicts[index] = .skip(ToolResult(effect: .refused, detail: Self.afterScreenAction))
                } else if ScriptCommand.isPlain(event.calls[index]) {
                    ranCommand = true
                    verdicts[index] = .run
                } else if declaration.needsFreshObservation {
                    screenAction = true
                    verdicts[index] = ranCommand ? .skip(ToolResult(effect: .refused, detail: Self.afterCommand)) : .run
                } else {
                    verdicts[index] = declaration.runsConcurrently ? .runTogether : .run
                }
            }
            return CallPlan(of: event.calls.count, verdicts: verdicts)
        }
        events.on("调用规则") { (event: CallWillExecute) -> CallBlock in
            if withdrawal.inThisStep { return .block(detail: ToolResult.afterWithdrawal.detail) }
            guard event.index > 0, event.hasSteer, ScriptCommand.isPlain(event.call) else { return .noOpinion }
            return .block(detail: Self.afterSteer)
        }
    }
}

/// 空转识别(ADR-0026 第 8 节),挂在调用编排与步边界上,三路信号共用一份状态:
/// - **连着被拦**:连着 `AgentLoop.stuckStepLimit` 步,这一步的调用都没有真的执行,收口、结局 `stuck`
///   (ADR-0024 4.4 第 8 条;2026-12-17 从循环里挪进来,行为不变);
/// - **同参数重复**:工具名 + 参数(排好键)与上一次执行的调用相同,执行到 `repeatLimit` 次为止,再发在调用编排上拦下;
///   被拦的归「连着被拦」,之后走那一路收口;
/// - **连续失败**:同一个工具连着失败 `repeatLimit` 次,中间没执行别的工具,收口。同一步里的几次失败算一次:
///   几个调用一起发出去时模型还没看到第一个的报错,没有机会换做法。
///
/// 只数真执行了的调用;中间执行了别的工具、或读进用户的话,都从零重数——纠正了方向,给新做法机会。
/// 收口之后照 ADR-0026 第 6 节收尾一问(由挂在「一轮收尾」上的挂钩发)。最多空转 6 步(同参数执行 3 步 + 被拦 3 步)。
/// 已知的副作用:轮询类用法(同一条命令反复跑、反复看屏幕等窗口出来)会被认成重复。
/// 已有的轮询类用法(等后台命令的 wait_script,ADR-0039)列在 `pollingTools` 里豁免这一路,连续失败与「连着被拦」照数;
/// 以后再遇到别的,照这个办法加。`look` 最多连 2 次的连环预算(`StreakBudgetExecutor`)不在这里,照旧
public final class SpinDetection: Sendable {
    /// 同一个调用最多连着执行几次;同一个工具最多连着失败几次
    public static let repeatLimit = 3
    /// 轮询类工具:本来就反复调同一个任务号,不算「同参数重复」(ADR-0039)。按名字判,与规则表、连环预算同一个办法;
    /// 中间插了它们的调用,别的前后两个相同调用不算连着
    public static let pollingTools: Set<String> = ["wait_script"]

    private let count = Counter()

    @discardableResult
    public init(_ events: LoopEvents) {
        events.on("空转识别") { [count] (_: RunDidStart) in count.reset() }
        events.on("空转识别") { [count] (_: InputDidArrive) -> AddedEntries in
            count.reset()
            return .noOpinion
        }
        events.on("空转识别") { [count] (event: PlanCalls) -> CallPlan in
            CallPlan(of: event.calls.count, verdicts: count.blockingRepeats(in: event.calls))
        }
        events.on("空转识别") { [count] (event: StepBoundary) -> StepDecision in
            // 先数上一步、判收不收口,再管这一步要读的插话:挪进来之前,数在每一步的末尾就数完了,
            // 第 3 步执行期间到的插话读不到(下一个步边界还没到就收口了)——这里先后相同
            let ending = count.advance(event.previous)
            if event.hasSteer { count.reset() }
            return ending.map { .end($0) } ?? .noOpinion
        }
    }

    /// 三路信号的状态;带锁,实例长住时并发的调用也数得对
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        /// 连着几步没有真的执行
        private var refused = 0
        /// 上一次执行的调用(工具名 + 排好键的参数)与它连着执行了几次
        private var lastRun: String?
        private var lastRuns = 0
        /// 连着失败的工具与次数
        private var failing: String?
        private var failures = 0
        /// 刚过去的这一步里,有没有调用是被「同参数重复」拦下的:这一路收口时原因写它,不写「连着被拦」
        private var repeatBlocked = false

        func reset() {
            lock.withLock {
                refused = 0
                lastRun = nil
                lastRuns = 0
                failing = nil
                failures = 0
                repeatBlocked = false
            }
        }

        /// 调用编排上:从「上一步为止」的状态顺着数这一步的调用(假定排到的都会执行;真执行了哪些,到下一个步边界按实况重数),
        /// 同一个调用超过 `repeatLimit` 次的拦下。这里只看、不改「上一次执行」的状态,只记下这一步拦没拦
        func blockingRepeats(in calls: [ToolCall]) -> [Int: CallVerdict] {
            lock.withLock {
                var key = lastRun
                var runs = lastRuns
                var verdicts: [Int: CallVerdict] = [:]
                for (index, call) in calls.enumerated() {
                    if SpinDetection.pollingTools.contains(call.name) {
                        key = nil
                        continue
                    }
                    let this = Self.key(call)
                    if this == key { runs += 1 } else { key = this; runs = 1 }
                    if runs > SpinDetection.repeatLimit {
                        verdicts[index] = .skip(ToolResult(effect: .refused, detail: SpinDetection.repeatRefusal(call.name)))
                        repeatBlocked = true
                    }
                }
                return verdicts
            }
        }

        /// 步边界上:按上一步真执行了的调用重数三路信号,交回该收的口(不该收为 nil)。
        /// 上一步没有调用(这一轮的第一步、上一条回复没有调用)不数,「连着被拦」的旧数照旧
        func advance(_ step: [CallOutcome]?) -> TurnEnding? {
            lock.withLock {
                let blockedByRepeat = repeatBlocked
                repeatBlocked = false
                if let step, !step.isEmpty {
                    /// 这一步里已经记过一次失败的工具
                    var failed: Set<String> = []
                    for outcome in step where outcome.delivered && outcome.result.effect != .refused {
                        // 轮询类工具不算同参数重复,它还隔开了前后两个相同的调用;连续失败照数
                        if SpinDetection.pollingTools.contains(outcome.call.name) {
                            lastRun = nil
                            lastRuns = 0
                        } else {
                            let key = Self.key(outcome.call)
                            if key == lastRun { lastRuns += 1 } else { lastRun = key; lastRuns = 1 }
                        }
                        if outcome.result.ok {
                            failing = nil
                            failures = 0
                        } else {
                            let tool = outcome.call.name
                            if failing != tool {
                                failing = tool
                                failures = 1
                            } else if !failed.contains(tool) {
                                failures += 1
                            }
                            failed.insert(tool)
                        }
                    }
                    // 只有真的送进了执行器、效果又不是被拦的才算执行过
                    let ran = step.contains { $0.delivered && $0.result.effect != .refused }
                    // 让路的那一步不往上数:是用户插了话,不是 Agent 在空转
                    let withdrawn = step.contains { $0.result.isApprovalWithdrawn }
                    if ran { refused = 0 } else if !withdrawn { refused += 1 }
                }
                // 连续失败看整步:同一个工具失败两次、后面别的工具成功了,清零,不算
                if failures >= SpinDetection.repeatLimit, let tool = failing {
                    return TurnEnding(stuck: true, reason: "同一个工具 \(tool) 连着失败 \(SpinDetection.repeatLimit) 次,中间没有执行别的工具",
                                      cause: .repeatedFailure)
                }
                guard refused >= AgentLoop.stuckStepLimit else { return nil }
                if blockedByRepeat {
                    return TurnEnding(stuck: true, reason: "同一个调用连着执行 \(SpinDetection.repeatLimit) 次,再发被拦下,连着 \(refused) 步没有执行",
                                      cause: .repeatedCall)
                }
                return TurnEnding(stuck: true, reason: "连着 \(AgentLoop.stuckStepLimit) 步调用都被拦下、没有执行")
            }
        }

        /// 一个调用的身份:工具名 + 排好键的参数
        /// 命令的描述不算:只是模型的说法,换个说法再发同一条命令还是同一个调用
        private static func key(_ call: ToolCall) -> String {
            var arguments = call.arguments
            if call.name == "run_script", case .object(let fields) = arguments {
                arguments = .object(fields.filter { $0.key != ToolActivity.descriptionKey })
            }
            return call.name + "\u{1F}" + arguments.encoded()
        }
    }

    /// 同参数重复的拦截语(ADR-0026 第 8 节的文案):写明出路
    static func repeatRefusal(_ tool: String) -> String {
        "未执行:同一个调用(\(tool))已连续执行 \(repeatLimit) 次,再发还是会被拦。换一种做法,或收口写明卡在哪"
    }
}
