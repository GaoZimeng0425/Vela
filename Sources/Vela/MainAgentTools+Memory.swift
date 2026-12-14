import AgentCore
import Foundation
import Memory
import Session
import TaskBoard

/// 主 Agent 翻记录、记笔记要用的记忆与会话记录(ADR-0024 4.9 第 2、3 条)
struct MemoryAccess: Sendable {
    let store: MemoryStore
    /// 干活 Agent 的会话记录(按任务号给原文);nil = 只给记忆
    let journal: SessionJournal?
    var now: @Sendable () -> Date = Date.init
}

/// 翻记录的三种问法与记下来(ADR-0024 4.9 第 2、3 条)。每行结果标明是「原文」(账上、看板上、会话记录里还在的)
/// 还是「记忆」;读回来的都是资料:逐行压平、截长,行首的〔转义(与事件正文同一个数据边界)
extension MainAgentTools {
    /// 候选清单默认往前看几天
    static let candidateDays = 30
    /// 按编号取正文时整份最多几个字(检查点存档八段较长)
    static let entryTotalLimit = 8_000

    // MARK: - 翻记录

    /// 按参数分三种问法:task_id、entry、query / from / to(只能选一种)
    func searchHistory(_ args: JSONValue) async -> ToolResult {
        let taskID = Self.text(args, "task_id"), entry = Self.text(args, "entry")
        let query = Self.text(args, "query"), from = Self.text(args, "from"), to = Self.text(args, "to")
        let ranged = query != nil || from != nil || to != nil
        guard [taskID != nil, entry != nil, ranged].filter({ $0 }).count == 1 else {
            return .failure("参数冲突:按任务号只填 task_id;按编号只填 entry;按关键词与时间范围填 query、from、to(可只填其中几个)")
        }
        if let taskID {
            guard TaskDispatchReceipt.isWellFormedTaskID(taskID) else { return .failure("任务号「\(taskID)」写法不对") }
            return .success(Self.bounded(task(taskID), limit: Self.entryTotalLimit))
        }
        if let entry { return .success(Self.bounded(self.entry(entry), limit: Self.entryTotalLimit)) }
        return await candidates(query: query, from: from, to: to)
    }

    /// 按任务号:在跑的给看板上的状态;已结束的,会话记录还在给原文,已清给记忆里的档案;都没有答查无
    func task(_ taskID: String) -> [String] {
        let card = board.card(taskID: taskID)
        if let card, !card.column.isFinished { return Self.boardLines(card) }
        let archive = memory?.store.taskArchive(taskID: taskID)
        if let journalID = archive?.journalID ?? card?.journalID, let run = memory?.journal?.taskRun(journalID: journalID) {
            return Self.journalLines(run)
        }
        if let body = memory?.store.entry(id: taskID).flatMap({ $0.kind == .taskArchive ? $0.body : nil }) {
            return ["记忆 · 任务档案 \(taskID)(会话记录已清):"] + body.components(separatedBy: "\n")
        }
        if let card { return Self.boardLines(card) }
        return ["查无:看板上、会话记录里、记忆里都没有任务 \(taskID)"]
    }

    /// 按编号取一条记忆的正文;是任务档案的照任务号的办法取(会话记录还在就给原文)
    func entry(_ id: String) -> [String] {
        guard let found = memory?.store.entry(id: id) else { return ["查无:记忆里没有编号 \(id)"] }
        if found.kind == .taskArchive { return task(id) }
        return ["记忆 · \(found.kind.label) \(found.id)(\(Self.day(found.date))):"] + found.body.components(separatedBy: "\n")
    }

    /// 按关键词与时间范围:时间范围内每条记忆一行(字面对得上的在前,各自新到旧,截到上限),
    /// 带关键词时再附上主 Agent 账上字面对得上的原文行
    func candidates(query: String?, from: String?, to: String?) async -> ToolResult {
        let range: DateInterval
        switch Self.range(from: from, to: to, now: memory?.now() ?? Date()) {
        case .success(let value): range = value
        case .failure(let message): return .failure(message.text)
        }
        let list = memory?.store.candidates(matching: query, in: range)
        var ledgerHits: [String] = []
        if let query { ledgerHits = await ledgerSearch(query) }
        let days = "\(Self.day(range.start)) 至 \(Self.day(range.end))"
        guard !(list?.entries.isEmpty ?? true) || !ledgerHits.isEmpty else {
            return .success("查无:\(days) 的记忆里" + (query.map { "、账上的原文里都没有「\($0)」" } ?? "什么都没有"))
        }
        var lines: [String] = []
        if let list, !list.entries.isEmpty {
            lines.append("记忆候选(\(days),共 \(list.totalInRange) 条" + (query == nil ? "" : ",字面对得上 \(list.matchedCount) 条")
                         + (list.isTruncated ? ",只列前 \(list.entries.count) 条;对不上的太多就缩小时间范围" : "") + "):")
            lines += list.entries.map { "记忆 · " + MemoryCatalog.row($0) }
            lines.append("按编号取正文:search_history 只填 entry")
        }
        if !ledgerHits.isEmpty { lines += ["账上字面对得上的原文:"] + ledgerHits.map { "原文 · " + $0 } }
        return .success(Self.bounded(lines, limit: Self.searchTotalLimit))
    }

    /// 时间范围:yyyy-MM-dd(本地时间),to 含当天;不填 from 就从 to 往前 30 天,不填 to 就到现在
    static func range(from: String?, to: String?, now: Date) -> Result<DateInterval, RangeError> {
        let calendar = Calendar.current
        func day(_ text: String, _ name: String) -> Result<Date, RangeError> {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.isLenient = false
            guard let date = formatter.date(from: text) else { return .failure(RangeError(text: "\(name)「\(text)」不是 yyyy-MM-dd")) }
            return .success(calendar.startOfDay(for: date))
        }
        var end = now
        if let to {
            switch day(to, "to") {
            case .success(let date): end = calendar.date(byAdding: .day, value: 1, to: date)!.addingTimeInterval(-0.001)
            case .failure(let error): return .failure(error)
            }
        }
        var start = calendar.date(byAdding: .day, value: -candidateDays, to: end)!
        if let from {
            switch day(from, "from") {
            case .success(let date): start = date
            case .failure(let error): return .failure(error)
            }
        }
        guard start <= end else { return .failure(RangeError(text: "from 晚于 to")) }
        return .success(DateInterval(start: start, end: end))
    }

    struct RangeError: Error, Equatable { let text: String }

    /// 本地日期 yyyy-MM-dd
    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// 看板上的一张卡(在跑的,或已结束却没有档案、没有会话记录的)
    static func boardLines(_ card: TaskCard) -> [String] {
        ["原文 · 看板上的任务 \(card.taskID)(\(card.kind ?? "?"),\(card.column.rawValue)):",
         "说明:" + card.instruction]
            + card.steps.suffix(10).map { "- \($0.tool):\($0.note)" }
            + (card.conclusion.map { ["结论:" + $0] } ?? []) + (card.failureDetail.map { ["失败:" + $0] } ?? [])
    }

    /// 干活 Agent 会话记录里的这次运行
    static func journalLines(_ run: ArchiveSources.TaskRun) -> [String] {
        let result: String
        switch run.end {
        case nil: result = "无(进程中断)"
        case let end? where end.result == "completed": result = "完成" + (end.conclusion.map { "——" + $0 } ?? "")
        case let end?: result = "失败(\(end.failureReason ?? "error"))" + (end.detail.map { ":" + $0 } ?? "")
        }
        return ["原文 · 任务 \(run.taskID) 的会话记录 \(run.journalID)(\(run.kind)):",
                "说明:" + (run.instruction ?? "读不出"), "结果:" + result]
            + run.steps.map { "- \($0.tool):\($0.note)" }
    }

    /// 读回来的各行:压平、截长、转义,整份截到上限
    static func bounded(_ lines: [String], limit: Int) -> String {
        var text = ""
        for row in lines.map(searchRow) {
            guard text.count + 1 + row.count <= limit else {
                text += "\n(还有更多,没列出)"
                break
            }
            text += (text.isEmpty ? "" : "\n") + row
        }
        return text
    }

    // MARK: - 记下来

    /// 记一条笔记(text:照抄用户这一轮的原话)或删一条(delete:笔记编号),二选一
    func saveNote(_ args: JSONValue) -> ToolResult {
        guard let memory else { return .failure("记忆没接上,记不了") }
        let text = Self.text(args, "text"), delete = Self.text(args, "delete")
        switch (text, delete) {
        case (nil, let id?):
            do {
                return try memory.store.deleteNote(id: id) ? .success("已删掉笔记 \(id)") : .failure("没有笔记 \(id)")
            } catch {
                return .failure("笔记 \(id) 没删掉:\(error)")
            }
        case (let text?, nil):
            let said = userInputs()
            guard let source = said.last else { return .failure("这一轮没有读到用户的话,笔记只记用户说过的原话") }
            let needle = Self.normalized(text)
            guard said.contains(where: { Self.normalized($0.said).contains(needle) }) else {
                return .failure("笔记要照抄用户这一轮说的原话;「\(text.prefix(40))」不在这一轮用户的话里")
            }
            do {
                let id = try memory.store.saveNote(MemoryNote(text: text, ledgerSeq: source.ledgerSeq, inputID: source.inputID,
                                                              savedAt: memory.now()))
                return .success("已记下:笔记 \(id)(出处:账上 #\(source.ledgerSeq))")
            } catch {
                return .failure("笔记没记进去:\(error)")
            }
        default:
            return .failure("参数冲突:记笔记只填 text,删笔记只填 delete")
        }
    }

    /// 比对照抄用:空白(含换行)压成一个空格、去首尾
    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
