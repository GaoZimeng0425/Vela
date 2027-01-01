import AgentCore
import Foundation
import SessionCore

/// 派给干活 Agent 的一件任务(ADR-0024 4.2)的一轮:一条 task.<kind> 事件开第一轮;结束后收到捎话接着做,开下一轮
public struct WorkerTask: Sendable, Equatable {
    /// 任务号(事件的 subject)
    public let taskID: String
    /// 任务类型(= profile id)
    public let kind: String
    /// 任务说明(主 Agent 写的,必须自足,4.2 第 4 条;直通时是入口配置里的固定说明)
    public let instruction: String
    /// 资料段(直通时的来历与夹好的外来正文;主 Agent 派的为空):拼进模型看到的开场,
    /// 但任务说明的读回(档案、翻记录、看板)只取 instruction
    public let material: String
    /// 触发这次运行的事件序号
    public let triggerSeq: Int
    /// 根事件序号
    public let rootSeq: Int

    /// 第几轮
    public let round: Int
    /// 接着哪场会话做;第一轮为 nil(新建一场)
    public let resumes: String?
    /// 在哪个目录里干:外部 agent 第一轮要有,别的用不上
    public let folder: String?

    public init(taskID: String, kind: String, instruction: String, material: String = "", triggerSeq: Int, rootSeq: Int,
                round: Int = 1, resumes: String? = nil, folder: String? = nil) {
        self.folder = folder
        self.round = round
        self.resumes = resumes
        self.taskID = taskID
        self.kind = kind
        self.instruction = instruction
        self.material = material
        self.triggerSeq = triggerSeq
        self.rootSeq = rootSeq
    }
}

/// 运行中的进度(节点适配器把它发成 task.progress,4.5 第 4 条)
public enum WorkerTaskProgress: Sendable, Equatable {
    /// 开工;带这次运行的会话 id(运行中与崩溃后都能按它点开步骤)
    case started(journalID: String?)
    /// 开始走一步:工具名、这一步的说明、调用 id(结束时按它对上同一行)
    case stepStarted(tool: String, detail: String, callID: String)
    /// 走完一步:工具名 + 一句话结果 + 调用 id(按它在会话记录里找这一步的工具结果全文)+ 说明 + 成没成。
    /// 被循环拦下、没执行的调用只有这一条,没有开始那条
    case step(tool: String, note: String, callID: String, detail: String, ok: Bool)
    /// 进入等放行
    case approvalPending
    /// 离开等放行(放行了,或被拒、超时、停止后接着收尾)
    case approvalSettled
}

/// 失败的原因(写法与看板的 TaskFailureReason 一致)
public enum WorkerTaskFailure: String, Sendable, Equatable {
    case stepsExhausted
    /// 原地打转:连着几步调用都在执行前被拦下,提前收口(AgentLoop 的 stuck)
    case stuck
    case approvalDenied
    case error
    case stopped
    /// 输出被截断(ADR-0026 4.2):被截断的回复原本带工具调用,任务做不下去(ADR-0026 第 15 节)
    case truncated
}

/// 一次运行交付的结果(节点适配器把它发成 task.completed / task.failed)
public struct WorkerTaskResult: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case completed(conclusion: String)
        case failed(WorkerTaskFailure, detail: String?)
    }

    public let outcome: Outcome
    /// 这次运行的会话 id(没有落盘的会话时为 nil)
    public let journalID: String?
    /// 捎话:读到几条、没读几条
    public let noticesRead: Int
    public let noticesUnread: Int
    /// 这次运行账上各条回复的用量合计(ADR-0026 第 3 节,任务卡上那一行用它);没数据为 nil
    public let usage: AgentCore.TokenUsage?

    /// 放进了插队格、到收尾都没读到的(派过活的任务要接着读,见 ADR-0044)
    public let unread: [UserMessage]

    public init(outcome: Outcome, journalID: String?, noticesRead: Int, noticesUnread: Int, usage: AgentCore.TokenUsage? = nil,
                unread: [UserMessage] = []) {
        self.unread = unread
        self.outcome = outcome
        self.journalID = journalID
        self.noticesRead = noticesRead
        self.noticesUnread = noticesUnread
        self.usage = usage
    }
}
