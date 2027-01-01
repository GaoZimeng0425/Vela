import Foundation

/// 按需查的几类记忆(ADR-0024 4.9 第 1 条、ADR-0068 ②):都由程序写;笔记是 2027-01 之前照抄的用户原话,不再新增。
public enum MemoryKind: String, Sendable, Equatable, CaseIterable {
    /// 任务档案:每个任务结束时一条(按月追加进一个文件)
    case taskArchive
    /// 检查点存档:每次压缩做出来的检查点原样一份
    case checkpointArchive
    /// 笔记:主 Agent 照抄的用户原话
    case note
    /// 每天一篇:梦境写的,一天一个文件
    case day
    /// 主题页:梦境写的,一个主题一个文件
    case page

    /// 目录与候选清单里的中文叫法
    public var label: String {
        switch self {
        case .taskArchive: "任务"
        case .checkpointArchive: "检查点"
        case .note: "笔记"
        case .day: "每天一篇"
        case .page: "主题页"
        }
    }
}

/// 记忆里的一条(读回来的统一形状):编号、类别、时间、一行说明、正文(盘上这一条的原文,已抹过密钥)。
public struct MemoryEntry: Sendable, Equatable {
    /// 编号:任务档案就是任务号(`t-…`),检查点 `c-` + 6 位十六进制,笔记 `n-` + 6 位十六进制,
    /// 每天一篇就是那天(`yyyy-MM-dd`),主题页就是标题
    public let id: String
    public let kind: MemoryKind
    /// 这一条的时刻:任务档案取结束时刻(没有就取派出时刻),检查点取入账时刻,笔记取记下的时刻
    public let date: Date
    /// 一行说明(4.9 第 4 条):给记忆目录与候选清单用,由程序取、不调模型
    public let line: String
    /// 正文:盘上这一条的 Markdown 原文
    public let body: String
}

extension MemoryEntry {
    /// 任务档案这一条解析回字段;不是任务档案(或读不出)为 nil
    public var taskArchive: TaskArchive? {
        kind == .taskArchive ? MemoryMarkdown.parseTask(Substring(body)) : nil
    }
}

/// 一条任务档案(4.9 第 1、4 条):任务结束时由组装根照看板上这张卡写;清理前对账时从干活 Agent 的会话记录补。
public struct TaskArchive: Sendable, Equatable {
    /// 任务怎么收的尾
    public enum Outcome: Sendable, Equatable {
        case completed
        case failed
        case stopped
        /// 进程中途退出,会话记录里没有收尾行(清理前对账补写时用,4.9 第 9 条)
        case interrupted
    }

    /// 档案里的一步:工具名 + 一句话结果
    public struct Step: Sendable, Equatable {
        public let tool: String
        public let note: String

        public init(tool: String, note: String) {
            self.tool = tool
            self.note = note
        }
    }

    public let taskID: String
    /// 任务类型;读不出为 nil
    public let kind: String?
    /// 任务说明原文
    public let instruction: String
    public let outcome: Outcome
    /// 结论(完成时)
    public let conclusion: String?
    /// 失败或停止的一句话(原因 + 补充说明)
    public let failure: String?
    public let dispatchedAt: Date?
    public let startedAt: Date?
    public let endedAt: Date?
    public let steps: [Step]
    /// 干活 Agent 的会话记录 id
    public let journalID: String?
    /// 捎话:读到几条、没读几条
    public let noticesRead: Int?
    public let noticesUnread: Int?
    /// 这件任务花掉的 token,一行(ADR-0026 第 3 节);没数据(旧任务、接口没回报)为 nil,落盘时不写这一行。
    /// Memory 是叶子模块,存的是渲染好的展示串(应用侧 `TaskUsageLine` 的产出):数目的刻度与占比口径全应用只有一处,
    /// 这里不自己排版。产出只有数字与单位,抹密钥时原样带过
    public let usage: String?
    /// 第几轮(结束后接着做的,一轮写一节);第一轮是 1,记忆里不另写
    public let round: Int

    public init(taskID: String, kind: String?, instruction: String, outcome: Outcome, conclusion: String? = nil,
                failure: String? = nil, dispatchedAt: Date? = nil, startedAt: Date? = nil, endedAt: Date? = nil,
                steps: [Step] = [], journalID: String? = nil, noticesRead: Int? = nil, noticesUnread: Int? = nil,
                usage: String? = nil, round: Int = 1) {
        self.round = round
        self.taskID = taskID
        self.kind = kind
        self.instruction = instruction
        self.outcome = outcome
        self.conclusion = conclusion
        self.failure = failure
        self.dispatchedAt = dispatchedAt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.steps = steps
        self.journalID = journalID
        self.noticesRead = noticesRead
        self.noticesUnread = noticesUnread
        self.usage = usage
    }

    /// 定日期的时刻:结束,没有取派出,再没有取开工;都没有为 nil(写入时用写下的时刻)
    public var date: Date? { endedAt ?? dispatchedAt ?? startedAt }

    /// 任务号的写法(与 Session 的 `TaskDispatchReceipt.isWellFormedTaskID` 同一条规矩;Memory 是叶子,自带一份):
    /// ASCII 字母、数字、连字符、下划线,1–64 个。写法不对的档案拒写——它会进节标题和文件里
    public static func isWellFormedTaskID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0 == "-" || $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// 逐字段抹过密钥的副本(先抹再拼 Markdown,抹除碰不到标题与字段名);用量行只有数字与单位,原样带过
    func redacted() -> TaskArchive {
        TaskArchive(taskID: taskID, kind: kind.map(SecretRedactor.redact), instruction: SecretRedactor.redact(instruction),
                    outcome: outcome, conclusion: conclusion.map(SecretRedactor.redact), failure: failure.map(SecretRedactor.redact),
                    dispatchedAt: dispatchedAt, startedAt: startedAt, endedAt: endedAt,
                    steps: steps.map { Step(tool: SecretRedactor.redact($0.tool), note: SecretRedactor.redact($0.note)) },
                    journalID: journalID, noticesRead: noticesRead, noticesUnread: noticesUnread, usage: usage, round: round)
    }
}

/// 一份检查点存档(4.9 第 1 条):检查点入账的同时由主 Agent 那一侧留一份;清理前对账时从旧段补。
/// 出处是「会话记录段 id + 账序号」,按它查重。
public struct CheckpointArchive: Sendable, Equatable {
    /// 检查点条目的原文(八段)
    public let text: String
    /// 检查点条目所在的会话记录段;没有会话记录时为 nil
    public let journalID: String?
    /// 检查点条目的账序号
    public let ledgerSeq: Int
    /// 入账时刻
    public let recordedAt: Date

    public init(text: String, journalID: String?, ledgerSeq: Int, recordedAt: Date) {
        self.text = text
        self.journalID = journalID
        self.ledgerSeq = ledgerSeq
        self.recordedAt = recordedAt
    }
}

/// 一条笔记(4.9 第 2 条):照抄用户原话,带上出处(账上序号与那条输入的事件 id)。
public struct MemoryNote: Sendable, Equatable {
    /// 用户原话(可以是一句里的一段)
    public let text: String
    /// 摘录短于整句时,对上的那整句原话(出处上下文;按编号取正文时一并给出)
    public let context: String?
    /// 原话在主 Agent 账上的序号
    public let ledgerSeq: Int?
    /// 原话那条输入的 id(`event:<序号>`)
    public let inputID: String?
    public let savedAt: Date

    public init(text: String, context: String? = nil, ledgerSeq: Int?, inputID: String?, savedAt: Date) {
        self.text = text
        self.context = context
        self.ledgerSeq = ledgerSeq
        self.inputID = inputID
        self.savedAt = savedAt
    }
}
