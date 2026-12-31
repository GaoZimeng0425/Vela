import Foundation
import SessionCore

// 循环的十四个点(ADR-0028 第 3 节):能做决定的事件,与它们各自的结论类型。事件实例与共用的协议在 `LoopEvents.swift`

// MARK: - 结论:加话与追加条目

/// 追加的条目:只能是用户角色的话,带是哪个挂钩加的(ADR-0028 第 4 节)。只许在用户的话进来时、步边界、一轮收尾追加——
/// 那时账上没有没配对的调用;条目进模型投影,算压缩预算
public struct AddedEntries: LoopReply {
    public struct Entry: Sendable, Equatable {
        public let text: String
        /// 哪个挂钩加的;没写的由事件实例补上
        public var hook: String?
    }

    public var entries: [Entry]

    public init(_ texts: [String]) { entries = texts.map { Entry(text: $0, hook: nil) } }

    public static var noOpinion: AddedEntries { AddedEntries([]) }
    public var isEmpty: Bool { entries.isEmpty }

    public func merging(_ later: AddedEntries) -> AddedEntries {
        var merged = self
        merged.entries += later.entries
        return merged
    }

    public func attributed(to hook: String) -> AddedEntries {
        var stamped = self
        stamped.entries = entries.map { entry in
            var entry = entry
            if entry.hook == nil { entry.hook = hook }
            return entry
        }
        return stamped
    }
}

/// 请求尾部加的话,两种记法照老规矩(ADR-0024 4.8 第 9 条、4.9 第 10 条):每步都会变的记在请求戳里,每次请求都记;
/// 不常变的记进请求配置,变了才重记一条。挂钩加话时自己选哪一种。拼接顺序照旧:每步都变的在前、不常变的在后,
/// 各自按注册的先后,段与段之间换行;老的两段(状态块、记忆目录)逐字不变,新加的排在同类的最后
public struct TailAddition: LoopReply {
    /// 每步都会变的:接在状态块之后
    public var perStep: [String]
    /// 不常变的:接在记忆目录之后
    public var steady: [String]

    public init(perStep: [String] = [], steady: [String] = []) {
        self.perStep = perStep
        self.steady = steady
    }

    public static var noOpinion: TailAddition { TailAddition() }
    public var isEmpty: Bool { perStep.allSatisfy(\.isEmpty) && steady.allSatisfy(\.isEmpty) }

    public func merging(_ later: TailAddition) -> TailAddition {
        TailAddition(perStep: perStep + later.perStep, steady: steady + later.steady)
    }
}

// MARK: - 十四个点

/// 运行开始:每次运行的头上(一次 `run` 调用算一次运行)。留状态的挂钩在这里归零;不返回结论
public struct RunDidStart: LoopEvent, Equatable {
    public typealias Reply = Void
    /// 这一轮最多几步;nil = 不设上限
    public let stepLimit: Int?

    public init(stepLimit: Int?) { self.stepLimit = stepLimit }
    public static let name = "agent/run-start"
}

/// 一轮开头的输入(ADR-0028 第 1 节第 11 条):由循环入账,运行器不再自己入账——「用户的话进来时」只有一条路
public struct OpeningInput: Sendable, Equatable {
    /// 收件口里那条的事件 id;不是从收件口来的(干活 Agent 的任务说明)为 nil
    public let id: String?
    /// 入账的内容块:正文之外还可能带图片与附件块
    public let content: [ContentBlock]
    public var text: String { SessionRequestAssembly.text(of: content) }

    public init(id: String?, content: [ContentBlock]) {
        self.id = id
        self.content = content
    }

    public init(id: String?, text: String) {
        self.init(id: id, content: [.text(TextBlock(text: text))])
    }
}

/// 用户的话进来时:每条用户的话入账的时候——一轮开头的每一条,和步边界上读进的每条插队。
/// 挂钩能在这条话的紧后面追加用户角色的话
public struct InputDidArrive: LoopEvent, Equatable {
    public typealias Reply = AddedEntries
    public let text: String
    /// 收件口里那条的事件 id;不是从收件口来的为 nil
    public let id: String?
    /// 这条话将要入账的序号
    public let seq: Int
    /// 是不是这一轮开头的输入(其余是步边界上读进的插队)
    public let opening: Bool

    public init(text: String, id: String?, seq: Int, opening: Bool) {
        self.text = text
        self.id = id
        self.seq = seq
        self.opening = opening
    }

    public static let name = "agent/inbox/claimed"
}

/// 上一步里一个调用的下场:入账的结果,和它是不是真的送进了执行器
public struct CallOutcome: Sendable, Equatable {
    public let call: ToolCall
    public let result: ToolResult
    /// 真的送进了执行器;没送的是循环自己回的「未执行」,或挂钩拦下的
    public let delivered: Bool

    public init(call: ToolCall, result: ToolResult, delivered: Bool) {
        self.call = call
        self.result = result
        self.delivered = delivered
    }
}

/// 步边界(ADR-0024 4.4 第 2 条):每一步的开头,这一步什么都还没做——上一步的调用和结果都已入账,插队格还没收。
/// 能收口(这一轮到此为止,带原因;收了口就不收插队格,格里的留给运行器),能追加条目(收完插队之后入账,用户的话在前),
/// 能给请求尾部加话
public struct StepBoundary: LoopEvent, Equatable {
    public typealias Reply = StepDecision
    public let step: Int
    /// 这一轮最多几步;nil = 不设上限
    public let stepLimit: Int?
    /// 上一步的调用与入账的结果,按模型给的顺序;这一轮的第一步为 nil,上一步没有调用为空
    public let previous: [CallOutcome]?
    /// 插队格里还有没读的话,收了口之外就要在这一步读进来
    public let hasSteer: Bool
    /// 这一轮的最后一问:步数已用尽(只有设了上限才有这一问),不发请求,只认收口。`step` 是刚跑完的最后一步:同号的步边界问了两次(一次在它之前、一次在它之后),靠 `last` 分;
    /// 收尾那一步(不算进步数)的步号:设了上限是 `stepLimit + 1`,没设是最后一步加一,不与它撞号
    public let last: Bool

    public init(step: Int, stepLimit: Int?, previous: [CallOutcome]?, hasSteer: Bool, last: Bool = false) {
        self.step = step
        self.stepLimit = stepLimit
        self.previous = previous
        self.hasSteer = hasSteer
        self.last = last
    }

    public static let name = "agent/pre-step"
}

/// 原地打转是哪一路信号认出来的(ADR-0026 第 8 节):对用户都叫「原地打转」,任务卡与会话记录的详情照它写
public enum StuckReason: String, Sendable, Equatable, Codable {
    /// 连着几步调用都在执行前被拦下
    case refused
    /// 同一个调用(工具与参数都相同)连着执行,第 4 次起被拦下
    case repeatedCall
    /// 同一个工具连着失败,中间没执行别的工具
    case repeatedFailure
}

/// 这一轮到此为止(步边界上收的口)
public struct TurnEnding: Sendable, Equatable {
    /// 算不算原地打转(`LoopOutcome.stuck`);不算的按做完收口
    public let stuck: Bool
    /// 为什么收口
    public let reason: String
    /// 原地打转是哪一路信号(ADR-0026 第 8 节的三路);不算原地打转时没有意义
    public let cause: StuckReason

    public init(stuck: Bool, reason: String, cause: StuckReason = .refused) {
        self.stuck = stuck
        self.reason = reason
        self.cause = cause
    }
}

/// 步边界上的结论:收口、追加条目、请求尾部加话。几样可以同时给
public struct StepDecision: LoopReply {
    public var ending: TurnEnding?
    public var added: AddedEntries
    public var tail: TailAddition

    public init(ending: TurnEnding? = nil, added: AddedEntries = .noOpinion, tail: TailAddition = .noOpinion) {
        self.ending = ending
        self.added = added
        self.tail = tail
    }

    /// 收口
    public static func end(_ ending: TurnEnding) -> StepDecision { StepDecision(ending: ending) }

    public static var noOpinion: StepDecision { StepDecision() }
    public var closes: Bool { ending != nil }

    public func merging(_ later: StepDecision) -> StepDecision {
        var merged = self
        if merged.ending == nil { merged.ending = later.ending }
        merged.added = merged.added.merging(later.added)
        merged.tail = merged.tail.merging(later.tail)
        return merged
    }

    public func attributed(to hook: String) -> StepDecision {
        var stamped = self
        stamped.added = added.attributed(to: hook)
        return stamped
    }
}

/// 压缩之前:步边界上压缩检查要动手之前。能说「这次不压」,只对那一次有效;
/// 上下文超长的强制压缩不问、照压(ADR-0024 4.8 第 3 条)
public struct CompactionWillRun: LoopEvent, Equatable {
    public typealias Reply = CompactionDecision
    public let step: Int
    /// 这次请求账以外的部分,同交给压缩检查口的
    public let envelope: RequestEnvelope

    public init(step: Int, envelope: RequestEnvelope) {
        self.step = step
        self.envelope = envelope
    }

    public static let name = "agent/pre-compaction"
}

public struct CompactionDecision: LoopVerdict {
    public let skip: Bool

    private init(skip: Bool) { self.skip = skip }

    public static let noOpinion = CompactionDecision(skip: false)
    public static let skipCompaction = CompactionDecision(skip: true)
}

/// 取观察之后:传感器取到观察、入账之前。能改写也能替换——观察是模型的眼睛,这是最大的一项权,哪个挂钩用要单独审
public struct ObservationWillRecord: LoopEvent, Equatable {
    public typealias Reply = ObservationEdit
    public let step: Int
    public let observation: Observation

    public init(step: Int, observation: Observation) {
        self.step = step
        self.observation = observation
    }

    /// 换成改写后的观察。采集时刻留原来的:换的是内容,不是「这次观察什么时候拍的」
    /// (外部挂钩回的替换不带时刻,ADR-0028 第 12 节)
    public func amended(by reply: ObservationEdit) -> Self {
        guard let replacement = reply.replacement else { return self }
        return Self(step: step, observation: Observation(text: replacement.text, imageJPEG: replacement.imageJPEG,
                                                         capturedAt: observation.capturedAt))
    }

    public static let name = "agent/observation"
}

/// 改写或替换后的观察;没意见为 nil
public struct ObservationEdit: LoopReply {
    public let replacement: Observation?

    private init(replacement: Observation?) { self.replacement = replacement }

    public init(_ observation: Observation) { replacement = observation }
    public static let noOpinion = ObservationEdit(replacement: nil)
}

/// 请求的控制项:「请求发出前」的挂钩能改的只有这些(ADR-0028 第 4 节)。每项 nil = 不动,照客户端自己的设置
public struct RequestControls: LoopReply, Codable {
    /// 输出上限(token)
    public var maxOutputTokens: Int?
    /// 思考开关
    public var thinking: Bool?
    /// 思考强度
    public var thinkingEffort: String?

    public init(maxOutputTokens: Int? = nil, thinking: Bool? = nil, thinkingEffort: String? = nil) {
        self.maxOutputTokens = maxOutputTokens
        self.thinking = thinking
        self.thinkingEffort = thinkingEffort
    }

    public static var noOpinion: RequestControls { RequestControls() }
    /// 一项都没动
    public var isEmpty: Bool { self == Self.noOpinion }

    /// 按项合:后面的没动的那项,留前面挂钩定的
    public func merging(_ later: RequestControls) -> RequestControls {
        RequestControls(maxOutputTokens: later.maxOutputTokens ?? maxOutputTokens,
                        thinking: later.thinking ?? thinking,
                        thinkingEffort: later.thinkingEffort ?? thinkingEffort)
    }
}

/// 请求发出前:请求拼好、发给模型之前。看得到最终请求(只读);能改的只有控制项——
/// 不能换模型,不能动工具清单,不能往请求里加话(DSH 把同一个点标了废弃,教训写成约束)
public struct RequestWillSend: LoopEvent, Equatable {
    public typealias Reply = RequestControls
    public let step: Int
    public let request: ModelRequest
    /// 到这一步为止的控制项(前面的挂钩改过的);交回它就是没意见
    public let controls: RequestControls

    public init(step: Int, request: ModelRequest, controls: RequestControls) {
        self.step = step
        self.request = request
        self.controls = controls
    }

    public func amended(by reply: RequestControls) -> Self {
        Self(step: step, request: request, controls: reply)
    }

    public static let name = "agent/request"
}

/// 请求出错后:这次请求出错了,客户端已经分好类(ADR-0026 4.1)。能说重试(等多久、整步重发)或明确放弃;
/// 都没意见就放弃。上下文超长走强制压缩后重发,不问这里
public struct RequestDidFail: LoopEvent {
    public typealias Reply = RetryDecision
    public let step: Int
    /// 这次请求是这一步的第几次尝试(1 = 第一次)
    public let attempt: Int
    public let error: any Error

    public init(step: Int, attempt: Int, error: any Error) {
        self.step = step
        self.attempt = attempt
        self.error = error
    }

    public static let name = "agent/request-error"
}

public struct RetryDecision: LoopVerdict {
    /// 等多久再整步重发;明确放弃时为 nil
    public let delay: Duration?
    /// 是不是表了态:没意见为 false,后面挂钩的结论才轮得到
    public let decided: Bool

    private init(delay: Duration?, decided: Bool) {
        self.delay = delay
        self.decided = decided
    }

    /// 重试:等这么久,从压缩检查起重来(步边界不再问)
    public static func retry(after delay: Duration) -> RetryDecision { RetryDecision(delay: delay, decided: true) }
    /// 明确不重试:后面的挂钩不再问
    public static let giveUp = RetryDecision(delay: nil, decided: true)
    public static var noOpinion: RetryDecision { RetryDecision(delay: nil, decided: false) }
}

/// 回复入账前:模型的回复整理完、入账之前。只能减不能加——调用只能丢(留下的顺序不变),文字只能是原文删掉一些;
/// 改完循环校验,不过按挂钩出错算
public struct ReplyWillRecord: LoopEvent, Equatable {
    public typealias Reply = ReplyEdit
    public let step: Int
    public let reply: AssistantMessage
    /// 这次请求是不是收尾那一问(不带工具)
    public let wrapUp: Bool

    public init(step: Int, reply: AssistantMessage, wrapUp: Bool) {
        self.step = step
        self.reply = reply
        self.wrapUp = wrapUp
    }

    /// 换成减之后的回复。思考不归挂钩改:只换文字与调用,思考照原回复留着(回传要求与模型生成的逐字一致,ADR-0026 第 5 节)
    public func amended(by reply: ReplyEdit) -> Self {
        guard let replacement = reply.replacement else { return self }
        return Self(step: step, reply: AssistantMessage(text: replacement.text, calls: replacement.calls, reasoning: self.reply.reasoning),
                    wrapUp: wrapUp)
    }

    public static let name = "agent/reply"
}

/// 减之后的回复(只减文字与调用,思考不归它改);没意见为 nil
public struct ReplyEdit: LoopReply {
    public let replacement: AssistantMessage?
    /// 哪个挂钩给的(校验不过时,原因里写它)
    public private(set) var hook: String?

    private init(replacement: AssistantMessage?, hook: String? = nil) {
        self.replacement = replacement
        self.hook = hook
    }

    public init(_ reply: AssistantMessage) { replacement = reply }
    public static let noOpinion = ReplyEdit(replacement: nil)

    public func attributed(to hook: String) -> ReplyEdit {
        var stamped = self
        stamped.hook = hook
        return stamped
    }

    /// 减得对不对:留下的调用是原回复里的一段、顺序不变;文字是原文删出来的(原文里按顺序挑得出的字符)
    public func validates(against original: AssistantMessage) -> Bool {
        guard let replacement else { return true }
        return Self.isSubsequence(replacement.calls, of: original.calls)
            && Self.isSubsequence(Array(replacement.text), of: Array(original.text))
    }

    private static func isSubsequence<T: Equatable>(_ part: [T], of whole: [T]) -> Bool {
        var remaining = part[...]
        for element in whole {
            if remaining.first == element { remaining = remaining.dropFirst() }
        }
        return remaining.isEmpty
    }
}

/// 一个调用对应的工具在目录里的两个声明(ADR-0026 第 7 节):执行前要不要先看最新屏幕、能不能和别的调用同时跑。
/// 取自工具目录(`ToolSpec`),目录里没有的(模型编出来的名字)按默认——要看、不能并行,安全的一侧。
/// 给挂在「调用编排」上的挂钩定处置用;不下发给模型
public struct CallDeclaration: Sendable, Equatable {
    public let needsFreshObservation: Bool
    public let runsConcurrently: Bool

    public init(needsFreshObservation: Bool, runsConcurrently: Bool) {
        self.needsFreshObservation = needsFreshObservation
        self.runsConcurrently = runsConcurrently
    }

    /// 目录里查不到的工具:要看最新屏幕、不能并行
    public static let unknown = CallDeclaration(needsFreshObservation: true, runsConcurrently: false)
}

/// 调用编排:模型回了调用、执行之前。逐个给结论:执行(单独)、执行(可与同组的同时)、不执行(回喂的话)。
/// 前面挂钩定下的调用后面不再改,都没说的按「执行(单独)」
public struct PlanCalls: LoopEvent, Equatable {
    public typealias Reply = CallPlan
    public let step: Int
    /// 模型给的调用,按它给的顺序
    public let calls: [ToolCall]
    /// 每个调用对应的工具声明,与 `calls` 同序(ADR-0026 第 7 节)。没带的按 `CallDeclaration.unknown`
    public let declarations: [CallDeclaration]

    public init(step: Int, calls: [ToolCall], declarations: [CallDeclaration] = []) {
        self.step = step
        self.calls = calls
        self.declarations = declarations
    }

    /// 第 `index` 个调用的工具声明:没带、或带了但没对上的,按目录里查不到的算
    public func declaration(at index: Int) -> CallDeclaration {
        declarations.indices.contains(index) ? declarations[index] : .unknown
    }

    public static let name = "tools/plan"
}

/// 一个调用怎么处置
public enum CallVerdict: Sendable, Equatable {
    /// 执行(单独)
    case run
    /// 执行(可与同组的同时)
    case runTogether
    /// 不执行,回喂这条结果
    case skip(ToolResult)
}

/// 调用编排的结论:按调用在回复里的次序记
public struct CallPlan: LoopReply {
    /// 这一步一共有几个调用
    public private(set) var total: Int
    /// 没说的不在里面
    public var verdicts: [Int: CallVerdict]

    public init(of count: Int, verdicts: [Int: CallVerdict] = [:]) {
        total = count
        self.verdicts = verdicts
    }

    public static var noOpinion: CallPlan { CallPlan(of: 0) }
    /// 都定了:后面的挂钩不再问
    public var closes: Bool { total > 0 && verdicts.count >= total }

    public func merging(_ later: CallPlan) -> CallPlan {
        var merged = self
        if later.total > merged.total { merged.total = later.total }
        for (index, verdict) in later.verdicts where merged.verdicts[index] == nil { merged.verdicts[index] = verdict }
        return merged
    }
}

/// 调用执行前:编排说要执行的每一个调用,送进执行器(门控在里头)之前。能把这个调用拦下,回喂一条被拦的结果
public struct CallWillExecute: LoopEvent, Equatable {
    public typealias Reply = CallBlock
    public let step: Int
    /// 这是这一步的第几个调用(按模型给的顺序)
    public let index: Int
    public let call: ToolCall
    /// 插队格里有没有还没读的话(下一个步边界才读)。同时跑的那一批不看,一律 false
    public let hasSteer: Bool

    public init(step: Int, index: Int, call: ToolCall, hasSteer: Bool = false) {
        self.step = step
        self.index = index
        self.call = call
        self.hasSteer = hasSteer
    }

    public static let name = "tools/pre-execute"
}

public struct CallBlock: LoopVerdict {
    /// 拦下时回喂的结果
    public let result: ToolResult?

    private init(result: ToolResult?) { self.result = result }

    /// 拦下,效果 refused(没有被执行)
    public static func block(detail: String) -> CallBlock {
        CallBlock(result: ToolResult(effect: .refused, detail: detail))
    }

    public static var noOpinion: CallBlock { CallBlock(result: nil) }
}

/// 工具结果入账前:每个调用的结果回来、入账之前。只能改回喂的文字与附图;成败与效果等级不改,门控与装饰器链定的算数
public struct ResultWillRecord: LoopEvent, Equatable {
    public typealias Reply = ResultEdit
    public let step: Int
    public let call: ToolCall
    public let result: ToolResult

    public init(step: Int, call: ToolCall, result: ToolResult) {
        self.step = step
        self.call = call
        self.result = result
    }

    public func amended(by reply: ResultEdit) -> Self {
        Self(step: step, call: call, result: ToolResult(ok: result.ok, detail: reply.detail ?? result.detail,
                                                        image: reply.image ?? result.image, effect: result.effect,
                                                        // 文字被改写过,卡上的原文就不能照旧给
                                                        card: reply.detail == nil ? result.card : nil))
    }

    public static let name = "tools/post-execute"
}

/// 改写后的回喂文字与附图;nil 的那项不动。几个挂钩各改一项时按项合——前面的改文字、后面的只补图,两样都留
public struct ResultEdit: LoopReply {
    public let detail: String?
    public let image: Data?

    public init(detail: String? = nil, image: Data? = nil) {
        self.detail = detail
        self.image = image
    }

    public static let noOpinion = ResultEdit()

    /// 按项合:后面的没动的那项,留前面挂钩改的
    public func merging(_ later: ResultEdit) -> ResultEdit {
        ResultEdit(detail: later.detail ?? detail, image: later.image ?? image)
    }
}

/// 这一轮为什么结束
public enum TurnEndReason: Sendable, Equatable {
    /// 模型不再调工具
    case modelDone
    /// 步数用尽
    case stepLimit
    /// 原地打转:步边界上收的口里算原地打转的那种
    case stuck
    /// 步边界上挂钩收的口里不算原地打转的那种
    case hook
    /// 输出被截断(ADR-0026 4.2):模型的回复到了输出上限,这一轮按「输出被截断」收尾。收尾一问不因它再发
    case truncated
}

/// 一轮收尾:这一轮要结束了——模型不再调工具、步数用尽、原地打转,或步边界上收了口。
/// 能再发一次请求(请求尾部加一段指令,这次不带工具),能追加条目;一轮里循环只答应一次
public struct TurnWillEnd: LoopEvent, Equatable {
    public typealias Reply = TurnEndDecision
    public let reason: TurnEndReason
    /// 走到了第几步
    public let step: Int

    public init(reason: TurnEndReason, step: Int) {
        self.reason = reason
        self.step = step
    }

    public static let name = "agent/turn-stopping"
}

public struct TurnEndDecision: LoopReply {
    /// 再发一次请求:请求尾部加的指令
    public private(set) var again: TailAddition?
    public var added: AddedEntries

    private init(again: TailAddition?, added: AddedEntries) {
        self.again = again
        self.added = added
    }

    /// 再发一次
    public static func onceMore(tail: TailAddition, added: AddedEntries = .noOpinion) -> TurnEndDecision {
        TurnEndDecision(again: tail, added: added)
    }

    /// 不再发,只追加条目
    public static func adding(_ added: AddedEntries) -> TurnEndDecision { TurnEndDecision(again: nil, added: added) }

    public static var noOpinion: TurnEndDecision { TurnEndDecision(again: nil, added: .noOpinion) }
    public var closes: Bool { again != nil }

    public func merging(_ later: TurnEndDecision) -> TurnEndDecision {
        var merged = self
        if merged.again == nil { merged.again = later.again }
        merged.added = merged.added.merging(later.added)
        return merged
    }

    public func attributed(to hook: String) -> TurnEndDecision {
        var stamped = self
        stamped.added = added.attributed(to: hook)
        return stamped
    }
}

/// 一轮结束:结局定了之后。拿到这一轮的结局;不返回结论。出错中止的一轮没有结局,只发「运行结束」
public struct TurnDidEnd: LoopEvent, Equatable {
    public typealias Reply = Void
    public let outcome: LoopOutcome

    public init(outcome: LoopOutcome) { self.outcome = outcome }

    public static let name = "agent/turn-end"
}

/// 出错中止的原因
public struct LoopRunFailure: Sendable {
    /// `LoopAborted.reason`
    public let reason: String
    public let error: any Error
}

/// 运行结束:这次运行收尾的时候——做完、到墙、被打断、出错都算。拿到最终结局,做清理;不返回结论
public struct RunDidEnd: LoopEvent {
    public typealias Reply = Void
    /// 做完才有;出错中止(打断、放行被拒、模型出错、工具出错、挂钩出错)为 nil
    public let outcome: LoopOutcome?
    public let failure: LoopRunFailure?

    public init(outcome: LoopOutcome?, failure: LoopRunFailure?) {
        self.outcome = outcome
        self.failure = failure
    }

    public static let name = "agent/run-end"
}
