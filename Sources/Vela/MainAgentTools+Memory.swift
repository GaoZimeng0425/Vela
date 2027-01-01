import AgentCore
import Foundation
import Memory
import SecretVault
import Session
import TaskBoard

/// 主 Agent 翻记录、改长期记忆要用的(ADR-0024 4.9 第 3 条、ADR-0068)
struct MemoryAccess: Sendable {
    let store: MemoryStore
    /// 干活 Agent 的会话(按任务号给原文);nil = 只给记忆
    let sessions: AgentSessions?
    /// 翻记录的全文检索(ADR-0053):对账 + 查询都走它;nil = 没接(按词搜答没接上)
    let history: HistorySearch?
    /// `USER.md` 与 `MEMORY.md`;nil = 没接(测试)
    var longTerm: LongTermMemory?
    var now: @Sendable () -> Date = Date.init
}

/// 翻记录的三种问法与改长期记忆(ADR-0024 4.9 第 3 条、ADR-0068)。每行结果标明是「原文」(账上、看板上、会话记录里还在的)
/// 还是「记忆」;读回来的都是资料:逐行压平、截长,行首的〔转义(与事件正文同一个数据边界)
extension MainAgentTools {
    /// 候选清单默认往前看几天
    nonisolated static let candidateDays = 30
    /// 按编号取正文时整份最多几个字(检查点存档八段较长)
    static let entryTotalLimit = 8_000
    /// 按编号取正文时每行最多几个字:小结与主题页一段就是一行
    static let entryLineLimit = 1_000

    // MARK: - 翻记录

    /// 按参数分三种问法:task_id、entry、query / kind / from / to(只能选一种)。读记忆与会话记录都在后台做,不卡主线程
    func searchHistory(_ args: JSONValue) async -> ToolResult {
        let taskID = Self.text(args, "task_id"), entry = Self.text(args, "entry")
        let query = Self.text(args, "query"), from = Self.text(args, "from"), to = Self.text(args, "to")
        let kind = Self.text(args, "kind")
        let ranged = query != nil || from != nil || to != nil || kind != nil
        guard [taskID != nil, entry != nil, ranged].filter({ $0 }).count == 1 else {
            return .failure("参数冲突:按任务号只填 task_id;按编号只填 entry;按词与时间范围填 query、kind、from、to(可只填其中几个)")
        }
        let memory = self.memory
        if let taskID {
            guard TaskDispatchReceipt.isWellFormedTaskID(taskID) else { return .failure("任务号「\(taskID)」写法不对") }
            let card = board.card(taskID: taskID)
            let lines = await Task.detached { await Self.task(taskID, card: card, memory: memory) }.value
            return .success(Self.bounded(lines, limit: Self.entryTotalLimit))
        }
        if let entry {
            let card = TaskDispatchReceipt.isWellFormedTaskID(entry) ? board.card(taskID: entry) : nil
            let lines = await Task.detached { await Self.entry(entry, card: card, memory: memory) }.value
            return .success(Self.bounded(lines, limit: Self.entryTotalLimit, line: Self.entryLineLimit))
        }
        return await candidates(query: query, from: from, to: to, kind: kind)
    }

    /// 按任务号:在跑的给看板上的状态;已结束的,会话记录还在给原文,已清给记忆里的档案;都没有答查无。
    /// 记忆只读一遍(`card`:看板上这张卡,主线程上先取好)
    nonisolated static func task(_ taskID: String, card: TaskCard?, memory: MemoryAccess?) async -> [String] {
        if let card, !card.column.isFinished { return boardLines(card) }
        let found = memory?.store.entry(id: taskID).flatMap { $0.kind == .taskArchive ? $0 : nil }
        return await task(taskID, card: card, archived: found, memory: memory)
    }

    /// 同上,记忆里的那条已经取好
    nonisolated static func task(_ taskID: String, card: TaskCard?, archived: MemoryEntry?, memory: MemoryAccess?) async -> [String] {
        if let card, !card.column.isFinished { return boardLines(card) }
        let journalID = archived?.taskArchive?.journalID ?? card?.journalID
        if let journalID, let run = await memory?.sessions?.taskRun(sessionID: journalID) {
            return journalLines(run)
        }
        if let archived {
            // 会话记录不在(按保留期清掉,或 id 写法不对)、在却读不出(坏文件)、读得出却不是干活 Agent 的记录,三种分开说
            let state: SegmentState
            if let journalID, let found = await memory?.sessions?.segmentState(id: journalID) {
                state = found
            } else {
                state = .missing
            }
            let note = switch state {
            case .missing: "会话记录已清"
            case .unreadable: "会话记录读不出"
            case .readable: "会话记录不是干活 Agent 的"
            }
            return ["记忆 · 任务档案 \(taskID)(\(note)):"] + archived.body.components(separatedBy: "\n")
        }
        if let card { return boardLines(card) }
        return ["查无:看板上、会话记录里、记忆里都没有任务 \(taskID)"]
    }

    /// 按编号取一条记忆的正文;是任务档案的照任务号的办法取(会话记录还在就给原文)
    nonisolated static func entry(_ id: String, card: TaskCard?, memory: MemoryAccess?) async -> [String] {
        guard let found = memory?.store.entry(id: id) else { return ["查无:记忆里没有编号 \(id)"] }
        if found.kind == .taskArchive { return await task(id, card: card, archived: found, memory: memory) }
        var body = found.body.components(separatedBy: "\n")
        // 笔记:头部字段(出处、原话、时间)与正文之间的空行后标「正文:」——正文里自己写了「原话:」也分得清
        if found.kind == .note, let blank = body.firstIndex(of: "") { body.insert("正文:", at: blank + 1) }
        return ["记忆 · \(found.kind.label) \(found.id)(\(day(found.date))):"] + body
    }

    /// 按词与时间范围。给了 query:走全文检索(ADR-0053,先对账再查),记忆与原文一起按相关度排,
    /// 每条带命中处前后的摘要;只给时间范围:每条记忆一行按新到旧列清单,能按编号取到正文
    /// (原文没有编号可取,只在按词搜时列)。
    func candidates(query: String?, from: String?, to: String?, kind: String?) async -> ToolResult {
        let range: DateInterval
        switch Self.range(from: from, to: to, now: memory?.now() ?? Date()) {
        case .success(let value): range = value
        case .failure(let message): return .failure(message.text)
        }
        let days = "\(Self.day(range.start)) 至 \(Self.day(range.end))"
        guard let query else {
            if let kind { return .failure("kind 只在按词搜(query)时有意义;要只搜一类,连 query 一起给") }
            let memory = self.memory
            let list = await Task.detached { memory?.store.candidates(matching: nil, in: range) }.value
            guard let list, !list.entries.isEmpty else {
                return .success("查无:\(days) 的记忆里什么都没有")
            }
            var lines = ["记忆候选(\(days),共 \(list.totalInRange) 条"
                + (list.isTruncated ? ",只列前 \(list.entries.count) 条;太多就缩小时间范围" : "") + "):"]
            lines += list.entries.map { "记忆 · " + MemoryCatalog.row($0) }
            lines.append("按编号取正文:search_history 只填 entry")
            return .success(Self.bounded(lines, limit: Self.searchTotalLimit))
        }
        if let kind, SearchKind.all.contains(kind) == false {
            return .failure("kind 只认 \(SearchKind.all.joined(separator: " / "))")
        }
        guard let history = memory?.history else { return .failure("全文索引没接上,按词搜不了;不带 query 按时间范围列清单,或按编号取") }
        let hits = await Task.detached { await history.search(query, kind: kind, in: range) }.value
        guard !hits.isEmpty else { return .success("查无:\(days) 的记忆与原文里都没有「\(query)」") }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var lines = hits.map { hit -> String in
            let snippet = SearchIndex.snippet(terms: terms, in: hit.raw)
            if let label = HistorySearch.label(ofKind: hit.kind) {
                return "记忆 · \(hit.sourceID) \(Self.day(hit.day)) \(label):\(snippet)"
            }
            return "原文 · \(Self.day(hit.day)) \(snippet)"
        }
        if hits.contains(where: { HistorySearch.label(ofKind: $0.kind) != nil }) {
            lines.append("按编号取正文:search_history 只填 entry")
        }
        return .success(Self.bounded(lines, limit: Self.searchTotalLimit))
    }

    /// 时间范围:yyyy-MM-dd(本地时间),to 含当天;不填 from 就从 to 往前 30 天,不填 to 就到现在
    nonisolated static func range(from: String?, to: String?, now: Date) -> Result<DateInterval, RangeError> {
        let calendar = Calendar.current
        let parser = dayFormatter()
        func day(_ text: String, _ name: String) -> Result<Date, RangeError> {
            guard let date = parser.date(from: text) else { return .failure(RangeError(text: "\(name)「\(text)」不是 yyyy-MM-dd")) }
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
        guard start <= end else {
            return .failure(RangeError(text: to == nil ? "from「\(from ?? "")」晚于今天" : "from 晚于 to"))
        }
        return .success(DateInterval(start: start, end: end))
    }

    struct RangeError: Error, Equatable { let text: String }

    /// yyyy-MM-dd 的读写(公历、不宽松),时区随当前的 `Calendar.current`——每次现建一个,用户改了时区下次就跟上
    /// (一次查询只建几个,不值得为它缓存)。写出的日期与记忆目录里的(`MemoryMarkdown.day`)同一写法、同取本地时区;
    /// 这里另建一个是因为要解析模型给的日期,得不宽松(`2026-02-30` 不能滚成 3 月 2 日),盘上的写法不受它影响
    nonisolated static func dayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = Calendar.current.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }

    /// 本地日期 yyyy-MM-dd
    nonisolated static func day(_ date: Date) -> String {
        dayFormatter().string(from: date)
    }

    /// 看板上的一张卡(在跑的,或已结束却没有档案、没有会话记录的)
    nonisolated static func boardLines(_ card: TaskCard) -> [String] {
        ["原文 · 看板上的任务 \(card.taskID)(\(card.kind ?? "?"),\(card.column.rawValue)):",
         "说明:" + card.instruction]
            + card.steps.suffix(10).map { boardStep(TaskFeedBridge.step($0)) }
            + (card.conclusion.map { ["结论:" + $0] } ?? []) + (card.failureDetail.map { ["失败:" + $0] } ?? [])
    }

    /// 卡上的一步:动作名、说明(与界面同一份)、走到哪了。说明先收短:每行有截长(`searchLineLimit`),状态不能被截掉
    private nonisolated static func boardStep(_ step: ChatFeed.TaskEntry.Step) -> String {
        let doing = step.line.count > stepLineLimit ? step.line.prefix(stepLineLimit - 1) + "…" : step.line
        let state: String
        switch step.state {
        case .running: state = "进行中"
        case .ok:
            // 结果已经当说明写了的(旧步骤)、只有退出码的,不再写一遍
            let known = step.note.isEmpty || step.note == step.explanation || ScriptExit.code(in: step.note) != nil
            state = known ? "成功" : "成功:" + step.note
        case .failed:
            let reason = step.reason ?? "失败"
            state = reason.hasPrefix("失败") ? reason : "失败:" + reason
        }
        return "- \(doing):\(state)"
    }

    /// 一步的动作名与说明最多几个字
    private nonisolated static let stepLineLimit = 100

    /// 干活 Agent 会话记录里的这次运行
    nonisolated static func journalLines(_ run: ArchiveSources.TaskRun) -> [String] {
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
    static func bounded(_ lines: [String], limit: Int, line: Int = searchLineLimit) -> String {
        var text = ""
        for row in lines.map({ searchRow($0, limit: line) }) {
            guard text.count + 1 + row.count <= limit else {
                text += "\n(还有更多,没列出)"
                break
            }
            text += (text.isEmpty ? "" : "\n") + row
        }
        return text
    }

    // MARK: - 改长期记忆

    /// 改长期记忆(ADR-0068 第 3、4 条):加、改、删一行,或退回到某次改动之前。只在这一轮有用户的话时做——
    /// 网页、任务结果、Webhook 开的轮里没有,外来的话进不来
    func editMemory(_ args: JSONValue) -> ToolResult {
        guard let longTerm = memory?.longTerm else { return .failure("长期记忆没接上,改不了") }
        guard let said = userInputs().last else { return .failure("这一轮没有读到用户的话,长期记忆只记用户说过的") }
        let line = Self.text(args, "line"), old = Self.text(args, "old")
        do {
            if Self.text(args, "action") == "restore" { return try restoreMemory(longTerm, version: Self.text(args, "version")) }
            guard let file = Self.longTermFiles[Self.text(args, "file") ?? ""] else { return .failure("file 只认 user(USER.md)或 memory(MEMORY.md)") }
            if let line, !SecretRef.all(in: line).isEmpty { return .failure("这句话里有密钥,不能记") }
            let done = try longTerm.update(note: { "当场记:\($0)(出处:会话记录 #\(said.ledgerSeq))" }) { draft -> String in
                switch (Self.text(args, "action"), line, old) {
                case ("add", let line?, nil):
                    return "\(file.rawValue) 加了一行:" + (try draft.add(line, to: file))
                case ("change", let line?, let old?):
                    let changed = try draft.change(old, to: line, in: file)
                    return "\(file.rawValue) 改了一行:\(changed.old) → \(changed.new)"
                case ("remove", nil, let old?):
                    return "\(file.rawValue) 删了一行:" + (try draft.remove(old, from: file))
                default:
                    throw LongTermRejected(description: "参数不对:add 填 line;change 填 old 与 line;remove 填 old;restore 填 version")
                }
            }
            return .success(done)
        } catch {
            return .failure("长期记忆没改:\(error)")
        }
    }

    /// 没说退到哪一次的,给留着的旧版让模型挑
    private func restoreMemory(_ longTerm: LongTermMemory, version: String?) throws -> ToolResult {
        guard let version else {
            let kept = longTerm.versions().prefix(10).map { "\($0.id) \($0.note)" }
            return .success(kept.isEmpty ? "没有旧版可退" : Self.bounded(["退回到哪一次改动之前(再调一次,version 填编号;新的在前):"] + kept, limit: Self.searchTotalLimit))
        }
        try longTerm.restore(version)
        return .success("USER.md、MEMORY.md 与主题页已退回到 \(version) 那次改动之前")
    }

    private static let longTermFiles: [String: LongTermFile] = ["user": .user, "memory": .general]
}
