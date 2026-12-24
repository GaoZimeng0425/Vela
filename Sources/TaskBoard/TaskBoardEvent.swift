import Foundation

/// 看板收到的一条事件(ADR-0024 4.6):看板只依赖 Foundation,不认识 EventCore,
/// 由组装根的节点适配器把投递来的事件转成这个值类型再交进来。
/// 字段只取看板用得到的:来源(谁推的)与收到时刻都是 hub 盖的章,事件自己报不了。
public struct TaskBoardEvent: Sendable, Equatable {
    /// hub 的序号:经手记录按它对回事件日志
    public let seq: Int
    /// 事件类型(task.<kind>、task.progress……),见 TaskEventType
    public let type: String
    /// 任务号(事件的 subject);缺了套不上任何一张卡
    public let subject: String?
    /// 哪个节点交的(hub 盖章):卡上的「谁推的」
    public let source: String
    /// hub 收到的时刻:卡上的时刻一律取它,看板不看时钟
    public let recordedAt: TimeInterval
    /// 一句话给人看
    public let summary: String
    /// 正文的 JSON 原文(字段见 TaskEventBody);读不出就套不上
    public let body: Data

    public init(seq: Int, type: String, subject: String?, source: String, recordedAt: TimeInterval,
                summary: String = "", body: Data = Data("{}".utf8)) {
        self.seq = seq
        self.type = type
        self.subject = subject
        self.source = source
        self.recordedAt = recordedAt
        self.summary = summary
        self.body = body
    }
}

/// 任务事件的类型(ADR-0024 4.5 第 4 条的事件表)。
/// 后缀 progress / completed / failed / notice / stop / undelivered 留给系统,kind 不得占用。
public enum TaskEventType: Sendable, Equatable {
    /// `task.main.notice` 里的「类型」:给主 Agent 的捎话,不是一种活
    public static let mainKind = "main"

    /// task.<kind>:派活,建卡
    case dispatch(kind: String)
    /// task.<kind>.notice:捎话
    case notice(kind: String)
    /// task.<kind>.stop:停止
    case stop(kind: String)
    /// task.progress:开工、进出等放行、每一步
    case progress
    /// task.completed
    case completed
    /// task.failed
    case failed
    /// task.undelivered:捎话或停止没送到
    case undelivered

    /// 留给系统的后缀:单独作 kind 或作第三段都按系统含义读
    public static let reservedSuffixes: Set<String> = ["progress", "completed", "failed", "notice", "stop", "undelivered"]

    /// 按类型名认;不是任务事件(或写法不对,如 task.progress.x、task.desktop.foo)返回 nil
    public init?(_ type: String) {
        let parts = type.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts[0] == "task", !parts.contains(where: \.isEmpty) else { return nil }
        switch parts.count {
        case 2:
            switch parts[1] {
            case "progress": self = .progress
            case "completed": self = .completed
            case "failed": self = .failed
            case "undelivered": self = .undelivered
            case let kind where Self.reservedSuffixes.contains(kind): return nil // task.notice / task.stop
            case let kind: self = .dispatch(kind: kind)
            }
        case 3 where !Self.reservedSuffixes.contains(parts[1]):
            switch parts[2] {
            case "notice": self = .notice(kind: parts[1])
            case "stop": self = .stop(kind: parts[1])
            default: return nil
            }
        default:
            return nil
        }
    }

    /// 结果事件(completed / failed):任务到此结束
    public var isResult: Bool {
        self == .completed || self == .failed
    }
}
