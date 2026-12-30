import Foundation

/// 看板的列(ADR-0024 4.6 第 2 条):已派 → 进行中 ⇄ 等放行 → 完成 / 失败 / 已停止
public enum TaskColumn: String, Sendable, Equatable, Codable, CaseIterable {
    /// 已派:派出去了还没人开工(含排在后面等的)
    case dispatched
    /// 进行中
    case running
    /// 等放行
    case awaitingApproval
    /// 完成
    case completed
    /// 失败
    case failed
    /// 已停止
    case stopped

    /// 完成、失败、已停止三列:任务已结束,卡不再走列
    public var isFinished: Bool {
        switch self {
        case .completed, .failed, .stopped: true
        case .dispatched, .running, .awaitingApproval: false
        }
    }
}

/// 失败的原因(task.failed 的 reason)。认不得的原文照存在 other 里,卡照样进「失败」。
public enum TaskFailureReason: Sendable, Equatable {
    /// 步数用尽
    case stepsExhausted
    /// 原地打转:连着几步调用都被拦下没有执行,提前收口
    case stuck
    /// 放行被拒(含超时)
    case approvalDenied
    /// 出错
    case error
    /// 已停止:卡进「已停止」而不是「失败」
    case stopped
    /// 进程重启:组装根补发(4.6 第 6 条)
    case processRestart
    /// 输出被截断(ADR-0026 4.2):模型的回复到了输出上限。这一版还没有谁报它
    case truncated
    case other(String)

    /// 正文里的写法
    public init(rawValue: String) {
        switch rawValue {
        case "stepsExhausted": self = .stepsExhausted
        case "stuck": self = .stuck
        case "approvalDenied": self = .approvalDenied
        case "error": self = .error
        case "stopped": self = .stopped
        case "processRestart": self = .processRestart
        case "truncated": self = .truncated
        default: self = .other(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .stepsExhausted: "stepsExhausted"
        case .stuck: "stuck"
        case .approvalDenied: "approvalDenied"
        case .error: "error"
        case .stopped: "stopped"
        case .processRestart: "processRestart"
        case .truncated: "truncated"
        case .other(let raw): raw
        }
    }
}

/// 一件任务花掉的 token(ADR-0026 第 3 节;任务卡上那一行用它):这次运行账上各条回复的用量合计。
/// 口径同 AgentCore 的 `TokenUsage`(输入含命中缓存的部分);看板只依赖 Foundation,不引 AgentCore,结果事件里的 JSON 由发的一侧换算。
/// 哪项没报就是 nil
public struct TaskTokenUsage: Sendable, Equatable, Codable {
    public let input: Int
    public let output: Int
    /// 输入里命中缓存的部分
    public let cachedInput: Int?
    /// 输出里是思考的部分
    public let reasoningOutput: Int?
    public let total: Int

    public init(input: Int, output: Int, cachedInput: Int? = nil, reasoningOutput: Int? = nil, total: Int? = nil) {
        self.input = input
        self.output = output
        self.cachedInput = cachedInput
        self.reasoningOutput = reasoningOutput
        self.total = total ?? input + output
    }
}

/// 一步走到哪了
public enum TaskStepState: String, Sendable, Equatable {
    case running, ok, failed

    /// 早先的进度没报成没成:按那句结果认——「失败:…」与不是 0 的「退出码 N」是没成
    init(legacyNote note: String) {
        let exitPrefix = "退出码 "
        let badExit = note.hasPrefix(exitPrefix) && Int32(note.dropFirst(exitPrefix.count)).map { $0 != 0 } == true
        self = badExit || note.hasPrefix("失败:") ? .failed : .ok
    }
}

/// 卡上的一个步骤:工具名、这一步的说明、一句话结果、走到哪了;全文以干活 Agent 的会话记录为准(4.6 第 8 条)。
/// 开始时就添一行(进行中),结束时原地改状态,不另加一行:`seq` 与 `at` 一直是开始那条事件的
public struct TaskStep: Sendable, Equatable {
    public let seq: Int
    public let tool: String
    /// 一句话结果;还在跑为空
    public internal(set) var note: String
    public let at: TimeInterval
    /// 这一步的调用 id(按它在会话记录里找工具结果全文;早先的进度没有,为 nil)
    public var callID: String?
    /// 这一步的说明(模型写的描述,或命令、应用名这类目标);早先的进度没有,为 nil
    public internal(set) var detail: String?
    public internal(set) var state: TaskStepState = .ok
}

/// 一笔经手做了什么
public enum TaskHandlingAction: Sendable, Equatable {
    /// 推到哪一列(建卡也算:推进「已派」)
    case moved(to: TaskColumn)
    /// 走了一步(不换列;明细在 steps)
    case stepped
    /// 捎话(不换列)
    case notice
    /// 停止请求(不换列;卡由干活 Agent 随后的结果推进「已停止」)
    case stop
    /// 捎话或停止没送到(不换列)
    case undelivered
}

/// 一笔经手:谁(事件来源)、何时(hub 收到的时刻)、做了什么;seq 对回事件日志里的那条事件
public struct TaskHandling: Sendable, Equatable {
    public let seq: Int
    public let actor: String
    public let at: TimeInterval
    public let action: TaskHandlingAction
    /// action 是 undelivered 时:不为 0 = 停止到的时候它自己早结束了,停掉了它派出的这么多件
    public internal(set) var stoppedBelow = 0
}

/// 一张任务卡(ADR-0024 4.6 第 3 条):状态全由事件算出,不另存。
public struct TaskCard: Sendable, Equatable {
    /// 任务卡上「任务说明」读不出时写的字(4.6 第 9 条)
    public static let unreadableInstruction = "读不出"

    public let taskID: String
    /// 任务类型;结果事件先到、没有任务事件时为 nil(读不出)
    public internal(set) var kind: String?
    /// 任务说明;没有任务事件时为「读不出」
    public internal(set) var instruction: String
    public internal(set) var column: TaskColumn
    /// 谁在做:最近一次推这张卡的干活 Agent(进度或结果的来源);还没人开工为 nil
    public internal(set) var worker: String?
    /// 派它的任务号;主 Agent 派的、旧事件里没记的为 nil
    public internal(set) var dispatchedBy: String?
    /// 这件活来自哪条待办的编号(派活事件体 `todo` 的「t5」→ 5,ADR-0056 第 9 条);不来自待办、旧事件没记的为 nil。
    /// 待办交接的协调器按它对号(只认待办**现在**的 `handoff.taskID`,旧任务不碰)
    public internal(set) var todoNumber: Int?
    /// 派出的时刻(任务事件的收到时刻);没有任务事件时为 nil
    public internal(set) var dispatchedAt: TimeInterval?
    /// 开工的时刻
    public internal(set) var startedAt: TimeInterval?
    /// 结束的时刻(结果事件的收到时刻)
    public internal(set) var endedAt: TimeInterval?
    public internal(set) var steps: [TaskStep] = []
    /// 第几轮:结束后接着做一次加一(`task.progress` 的 restart);第一轮是 1
    public internal(set) var round = 1
    /// 本轮的步骤从 `steps` 的第几个起
    var roundStepStart = 0
    /// 本轮走过的步骤(任务档案一轮写一节)
    public var roundSteps: [TaskStep] { Array(steps.dropFirst(roundStepStart)) }
    /// 结论(完成时)
    public internal(set) var conclusion: String?
    /// 失败或停止的原因
    public internal(set) var failureReason: TaskFailureReason?
    /// 失败的补充说明
    public internal(set) var failureDetail: String?
    /// 干活 Agent 的会话记录 id:展开历史任务时按它读全文
    public internal(set) var journalID: String?
    /// 捎话:读到几条、没读几条(结果事件里报的)
    public internal(set) var noticesRead: Int?
    public internal(set) var noticesUnread: Int?
    /// 这件任务花掉的 token(结果事件里报的;没报为 nil)。这一版只收不显示,卡上那一行等 ADR-0026 第 1 步
    public internal(set) var usage: TaskTokenUsage?
    /// 经手记录,按 seq 升序。一步只记一笔(走完时);开始那条事件不记
    public internal(set) var handlings: [TaskHandling] = []
    /// 最近一条推动这张卡的事件的序号:每变一次就变大(手机按它分新旧)
    public internal(set) var lastEventSeq = 0

    init(taskID: String, kind: String?, instruction: String, column: TaskColumn, dispatchedAt: TimeInterval?) {
        self.taskID = taskID
        self.kind = kind
        self.instruction = instruction
        self.column = column
        self.dispatchedAt = dispatchedAt
    }

    /// 记下推动它的那条事件的序号
    func stamped(_ seq: Int) -> TaskCard {
        var card = self
        card.lastEventSeq = seq
        return card
    }
}
