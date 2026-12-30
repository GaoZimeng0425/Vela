import Foundation

/// 任务事件正文的字段(ADR-0024 4.5 第 4 条说「字段名实施时定」,这里定)。
/// 看板只读自己用得到的字段;写事件的一方(主 Agent、干活 Agent、组装根)照这些名字写。
/// 必填的缺了就算读不出——套不上,记错跳过(4.6 第 9 条)。
enum TaskEventBody {
    /// task.<kind>:{"instruction": 任务说明, "by": 派活的任务号}。`by` 是程序写的,没有就是主 Agent 派的(ADR-0044)。
    /// `todo` 也是程序写的(ADR-0056 第 9 条):这件活来自哪条待办(短号「t5」),没有就是不来自任何待办
    struct Dispatch: Decodable {
        let instruction: String
        let by: String?
        let todo: String?

        private enum CodingKeys: String, CodingKey { case instruction, by, todo }

        /// `by` 读不出就当没写:它只管卡上写谁派的,不能为它丢掉整张卡。`todo` 同一款:读不出当没有,不为它丢卡
        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            instruction = try fields.decode(String.self, forKey: .instruction)
            by = try? fields.decode(String.self, forKey: .by)
            todo = try? fields.decode(String.self, forKey: .todo)
        }
    }

    /// task.undelivered:看板只读「停止到的时候它自己早结束了、停掉了下面几件」
    struct Undelivered: Decodable {
        let stoppedBelow: Int?
    }

    /// task.progress:{"phase": 见 ProgressPhase, "tool": 工具名, "callID": 调用 id, "detail": 这一步的说明(stepStart、step),
    /// "note": 一句话结果, "ok": 成没成(step), "journalID": 会话记录 id(start), "round": 第几轮(restart)}。
    /// `detail`、`ok` 与 stepStart 是 2026-12-23 加的,早先的事件没有
    struct Progress: Decodable {
        let phase: ProgressPhase
        let tool: String?
        let note: String?
        let callID: String?
        let journalID: String?
        let detail: String?
        let ok: Bool?
        /// restart:开的是第几轮
        let round: Int?
    }

    enum ProgressPhase: String, Decodable {
        /// 开工:已派 → 进行中
        case start
        /// 进入等放行:进行中 → 等放行
        case approvalPending
        /// 离开等放行(放行了,或被拒、超时后接着收尾):等放行 → 进行中
        case approvalSettled
        /// 开始走一步:卡上添一行(进行中),不换列
        case stepStart
        /// 走完一步:开始时添的那一行改状态;没有那一行(早先的事件、被循环拦下的调用)就添一行。不换列
        case step
        /// 结束的任务接着做:完成、失败、已停止 → 已派,开下一轮
        case restart
    }

    /// 两种结果事件的正文共用的键
    private enum ResultKeys: String, CodingKey { case conclusion, reason, detail, journalID, noticesRead, noticesUnread, usage }

    /// task.completed:{"conclusion", "journalID", "noticesRead", "noticesUnread", "usage"}
    struct Completed: Decodable {
        let conclusion: String?
        let journalID: String?
        let noticesRead: Int?
        let noticesUnread: Int?
        /// 这次运行的用量合计(ADR-0026 第 3 节);没报为 nil
        let usage: TaskTokenUsage?

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: ResultKeys.self)
            conclusion = try c.decodeIfPresent(String.self, forKey: .conclusion)
            journalID = try c.decodeIfPresent(String.self, forKey: .journalID)
            noticesRead = try c.decodeIfPresent(Int.self, forKey: .noticesRead)
            noticesUnread = try c.decodeIfPresent(Int.self, forKey: .noticesUnread)
            usage = lenientUsage(c)
        }
    }

    /// task.failed:{"reason": 见 TaskFailureReason, "detail", "journalID", "noticesRead", "noticesUnread", "usage"}
    struct Failed: Decodable {
        let reason: String
        let detail: String?
        let journalID: String?
        let noticesRead: Int?
        let noticesUnread: Int?
        /// 这次运行的用量合计;没报为 nil
        let usage: TaskTokenUsage?

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: ResultKeys.self)
            reason = try c.decode(String.self, forKey: .reason)
            detail = try c.decodeIfPresent(String.self, forKey: .detail)
            journalID = try c.decodeIfPresent(String.self, forKey: .journalID)
            noticesRead = try c.decodeIfPresent(Int.self, forKey: .noticesRead)
            noticesUnread = try c.decodeIfPresent(Int.self, forKey: .noticesUnread)
            usage = lenientUsage(c)
        }
    }

    /// 用量只是给人看的一行:形状不对就当没报,不连累整条结果事件(别的字段照旧,读不出整条跳过)
    private static func lenientUsage(_ c: KeyedDecodingContainer<ResultKeys>) -> TaskTokenUsage? {
        (try? c.decodeIfPresent(TaskTokenUsage.self, forKey: .usage)) ?? nil
    }

    /// task.<kind>.notice:{"text": 要带的话};stop、undelivered 不读正文
    struct Notice: Decodable {
        let text: String?
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
