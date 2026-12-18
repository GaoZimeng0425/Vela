import Foundation
import AgentCore
import SessionCore

// 分组(设计报告第 2 节):每本账转一场会话,41 个任务文件每个独立一场;被 restart 归档的、
// 被 resume 切回的各算独立一本。只读:这些函数只做 contentsOfDirectory、文件读、JSONDecoder,
// 不写盘、不改任何状态;不碰 prune,不用 ResumableCache。
// 账的拼法复用现有只读代码:ledgerBooks 分本 → loadLedger(head:neededOnly:false) 整本读
// (必须全量,默认 true 会按保留下界截链)→ rebuild 拼账(顺带给崩溃残留补「已取消」结果与替换,
// 补出的条目按设计报告 3.9 属上一轮收尾)。孤儿旁注(有旁注、无账、非新账第一段的散文件)
// 并进「头比它旧的最新一本」的日志尾,与 restoreLedger 的 orphanNotes 口径一致。

/// 一场待转换的会话:旧段、拼好的账与规划要用的全部原料。
struct UpgradeGroup {
    let kind: SessionUpgradeReport.Item.Kind
    /// 账头段 id / 任务文件 id = 转出的会话 id
    let sessionID: String
    /// 旧段 id,旧→新
    let segmentIDs: [String]
    /// 每段全部行,与 segmentIDs 同序
    let segmentLines: [[JournalLine]]
    /// 每段解析结果,与 segmentIDs 同序
    let parses: [SessionJournal.ParsedSession]
    /// 拼回的整本账(含 rebuild 补的收尾条目);规划与核对都以它为旧侧基准
    let conversation: Conversation
    /// 账序号 → 所属段 id(rebuild 的 seqsByFile 展开;补的条目不在其中)
    let segmentOfLedgerSeq: [Int: String]
    /// rebuild 补的收尾条目(崩溃残留的「已取消」结果与作废替换):不在任何段的会话记录里,
    /// 按设计报告 3.9 属上一轮收尾,规划时在上一轮关轮前转出
    let fillerEntries: [LedgerEntry]
    /// 折叠后模型视图里幸存的那条观察的账序号(设计报告 3.5:只有它转 user/message)
    let survivorObservationSeq: Int?
    /// 会话头创建时刻 = 最旧一段首行的时刻(epoch 毫秒)
    let createdAt: Int64
    /// 会话头的 Vela 自有属性(设计报告 3.1:取最旧段的 session-start)
    let vela: VelaSessionHeader
    /// 整本会话读走的旁注 id(含被作废的):旁注是否已读按它判
    let readInputIDs: Set<String>
    /// 并进日志尾的孤儿旁注(与时刻),已按旁注行序排好
    let orphanNotes: [(note: JournalEntry.InboxNote, time: Int64)]
    /// 原始行数与解码行数的差(坏行,容错跳过的);零表示账面干净
    let badLines: Int
    /// 分组期就确定的说明(坏行计数),进这一场的 notes
    let extraNotes: [String]
    /// 全部行数(核对报告用)
    var oldLines: Int { segmentLines.reduce(0) { $0 + $1.count } }

    /// 全部旁注(各段按行序 + 孤儿),规划收件口 splice 与核对收件口终态都用它
    var allNotes: [(note: JournalEntry.InboxNote, time: Int64)] {
        var result: [(JournalEntry.InboxNote, Int64)] = []
        for (lines, _) in zip(segmentLines, segmentIDs) {
            for line in lines {
                if case .inboxNote(let note) = line.entry {
                    result.append((note, Self.epochMilliseconds(line.timestamp)))
                }
            }
        }
        result += orphanNotes
        return result
    }

    static func epochMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// 原始行数:按换行字节切,空行不计(readLines 也静默丢空行,口径一致)。
    static func rawLineCount(of url: URL) -> Int {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return 0 }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).count
    }

    /// 首行是不是新格式的会话头(type: "session"):已转换的文件在幂等重跑时静默跳过。
    static func looksLikeEventLogFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64 * 1024), !data.isEmpty else { return false }
        let firstLine = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first ?? data
        guard let value = SessionCore.JSONValue.parse(String(decoding: firstLine, as: UTF8.self)) else { return false }
        return value["type"]?.stringValue == "session"
    }
}

enum SessionUpgradeGrouping {
    static func groups(journal: SessionJournal) -> (groups: [UpgradeGroup], warnings: [String]) {
        var warnings: [String] = []
        // 1. 解析根下全部记录文件(只读)。
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: journal.directory.path)) ?? [])
            .filter { $0.hasSuffix(UpgradePaths.journalSuffix) }
            .map { String($0.dropLast(UpgradePaths.journalSuffix.count)) }
            .sorted(by: >)
        var linesByID: [String: [JournalLine]] = [:]
        var parsesByID: [String: SessionJournal.ParsedSession] = [:]
        var rawLinesByID: [String: Int] = [:]
        for id in ids {
            guard let lines = try? SessionJournal.readLines(journal.fileURL(for: id)),
                  let parsed = SessionJournal.parse(lines, id: id) else {
                // 首行是会话头(type: "session")的是已转换的新格式文件(决策记录第 6 节第 1 步):
                // 幂等重跑时静默跳过;其余的才值得警告。
                if SessionUpgradeGrouping.looksLikeEventLogFile(journal.fileURL(for: id)) { continue }
                warnings.append("读不出或解析不了,跳过:\(id)")
                continue
            }
            linesByID[id] = lines
            parsesByID[id] = parsed
            rawLinesByID[id] = Self.rawLineCount(of: journal.fileURL(for: id))
        }
        // 2. 分本:第一本是当前本,其余按 restart/resume 的归档指针发现。
        let books = journal.ledgerBooks()
        var covered = Set<String>()
        var groups: [UpgradeGroup] = []
        var heads: [String] = []
        for book in books {
            heads.append(book.head)
            covered.formUnion(book.segmentIDs)
            // segmentIDs 是新→旧;倒过来成旧→新
            let ordered = book.segmentIDs.reversed()
            if let group = makeGroup(kind: .book, sessionID: book.head, segmentIDs: Array(ordered),
                                     journal: journal, orphanNotes: [], rawLinesByID: rawLinesByID) {
                groups.append(group)
            } else {
                warnings.append("这本账读不全,跳过:\(book.head)")
            }
        }
        // 3. 任务文件:逐个成场,不走 ledgerBooks。
        let taskIDs = ids.filter { parsesByID[$0]?.kind == .task }
        for id in taskIDs {
            covered.insert(id)
            if let group = makeGroup(kind: .taskRun, sessionID: id, segmentIDs: [id], journal: journal, orphanNotes: [],
                                     rawLinesByID: rawLinesByID) {
                groups.append(group)
            } else {
                warnings.append("任务文件读不全,跳过:\(id)")
            }
        }
        // 4. 散文件:不在任何本里、不是任务文件、有账的报警告;只有旁注的按孤儿并进
        //    「头比它旧的最新一本」的日志尾(与 restoreLedger 的 orphanNotes 口径一致)。
        var orphans: [(id: String, notes: [(JournalEntry.InboxNote, Int64)])] = []
        for id in ids where !covered.contains(id) {
            guard let parsed = parsesByID[id], parsed.kind == .agent else { continue }
            if parsed.hasLedger || parsed.startsBook {
                warnings.append("带账的 agent 记录不属于任何一本账,不转:\(id)")
                continue
            }
            let notes = unreadNotes(of: linesByID[id] ?? [], readIDs: parsed.readInputIDs)
            guard !notes.isEmpty else { continue }
            orphans.append((id, notes))
        }
        for orphan in orphans {
            // 孤儿文件比它的账新(收下输入后没写开场条目就退出的那次运行):
            // 头比它旧的最新一本 = 现有 book 头里 id 小于它的最大者。
            let candidate = heads.filter { $0 < orphan.id }.max()
            guard let head = candidate, let index = groups.firstIndex(where: { $0.sessionID == head && $0.kind == .book }) else {
                warnings.append("孤儿旁注找不到可并进的账,丢弃(旁注仍随旧文件保留):\(orphan.id)")
                continue
            }
            let existing = groups[index].orphanNotes + orphan.notes
            let rebuilt = makeGroup(kind: .book, sessionID: head,
                                    segmentIDs: groups[index].segmentIDs, journal: journal,
                                    orphanNotes: existing, rawLinesByID: rawLinesByID)
            if let rebuilt { groups[index] = rebuilt }
        }
        return (groups, warnings)
    }

    private static func makeGroup(kind: SessionUpgradeReport.Item.Kind, sessionID: String, segmentIDs: [String],
                                  journal: SessionJournal,
                                  orphanNotes: [(JournalEntry.InboxNote, Int64)],
                                  rawLinesByID: [String: Int]) -> UpgradeGroup? {
        let segmentLines = segmentIDs.map { (try? SessionJournal.readLines(journal.fileURL(for: $0))) ?? [] }
        let parses: [SessionJournal.ParsedSession]
        let conversation: Conversation
        let seqsBySegment: [[Int]]
        if kind == .book {
            // 必须全量:默认 neededOnly 会按保留下界截链,转换要整本;也不用 restoreLedger
            // (它过 memoryLedger,丢视图下界前缀)。
            guard let load = journal.loadLedger(head: sessionID, neededOnly: false) else { return nil }
            parses = load.segments
            guard parses.map(\.id) == segmentIDs else { return nil }
            let rebuilt = SessionJournal.rebuild(load.segments)
            conversation = rebuilt.conversation
            seqsBySegment = rebuilt.seqsByFile
        } else {
            guard let lines = segmentLines.first, let parsed = SessionJournal.parse(lines, id: sessionID) else { return nil }
            let rebuilt = SessionJournal.rebuild([parsed])
            parses = [parsed]
            conversation = rebuilt.conversation
            seqsBySegment = rebuilt.seqsByFile
        }
        // 账序号 → 段 id;rebuild 补的收尾条目不在任何段里。
        var segmentOfLedgerSeq: [Int: String] = [:]
        for (index, seqs) in seqsBySegment.enumerated() where index < segmentIDs.count {
            for seq in seqs { segmentOfLedgerSeq[seq] = segmentIDs[index] }
        }
        let fillerEntries = conversation.entries.filter { segmentOfLedgerSeq[$0.seq] == nil }
        // 幸存观察:折叠后模型视图里最后一条(keep=1 至多剩一条)。compactedForModel(keep=视图条数)
        // 不丢任何条目,items 与 modelViewSeqs 一一对应,补上公开接口缺的「带序号视图」。
        let viewSeqs = conversation.modelViewSeqs
        let viewItems = conversation.compactedForModel(keepingLatestObservations: max(viewSeqs.count, 1))
        var survivor: Int?
        for (seq, item) in zip(viewSeqs, viewItems) {
            if case .observation = item { survivor = seq }
        }
        // 会话头:取最旧段的 session-start(设计报告 3.1)。
        let oldestLines = segmentLines.first ?? []
        guard let startLine = oldestLines.first(where: { if case .sessionStart = $0.entry { return true }; return false }),
              case .sessionStart(let start) = startLine.entry else { return nil }
        var taskRun: TaskRunHeader?
        if let run = start.taskRun {
            taskRun = TaskRunHeader(taskID: run.taskID, profile: run.profile, triggerSeq: run.triggerSeq, rootSeq: run.rootSeq)
        }
        let vela = VelaSessionHeader(kind: start.kind.rawValue, model: start.model,
                                     frontApp: start.frontApp, taskRun: taskRun)
        let createdAt = oldestLines.first.map { UpgradeGroup.epochMilliseconds($0.timestamp) } ?? 0
        let readIDs = parses.reduce(into: Set<String>()) { $0.formUnion($1.readInputIDs) }
        // 坏行(设计报告第 7 节风险 9):readLines 容错跳行,核对两边都从丢行后的数据出发,
        // 缺行在这里数出来——按换行字节取原始行数,与解码行数相减;不因此判失败(旧运行时
        // 本来就是跳过坏行读的,行为保持)。
        let rawTotal = segmentIDs.reduce(0) { $0 + (rawLinesByID[$1] ?? 0) }
        let decodedTotal = segmentLines.reduce(0) { $0 + $1.count }
        let badLines = max(0, rawTotal - decodedTotal)
        var extraNotes: [String] = []
        if badLines > 0 {
            extraNotes.append("读 \(rawTotal) 行,坏 \(badLines) 行(解码 \(decodedTotal) 行)")
        }
        return UpgradeGroup(
            kind: kind, sessionID: sessionID, segmentIDs: segmentIDs,
            segmentLines: segmentLines, parses: parses,
            conversation: conversation, segmentOfLedgerSeq: segmentOfLedgerSeq,
            fillerEntries: fillerEntries, survivorObservationSeq: survivor,
            createdAt: createdAt, vela: vela,
            readInputIDs: readIDs, orphanNotes: orphanNotes,
            badLines: badLines, extraNotes: extraNotes)
    }

    /// 一份记录里没被读走(也没被作废)的旁注,按行序。
    static func unreadNotes(of lines: [JournalLine], readIDs: Set<String>) -> [(JournalEntry.InboxNote, Int64)] {
        var seen = Set<String>()
        var result: [(JournalEntry.InboxNote, Int64)] = []
        for line in lines {
            guard case .inboxNote(let note) = line.entry else { continue }
            guard !readIDs.contains(note.id), seen.insert(note.id).inserted else { continue }
            result.append((note, UpgradeGroup.epochMilliseconds(line.timestamp)))
        }
        return result
    }

    /// 原始行数:按换行字节切,空行不计(readLines 也静默丢空行,口径一致)。
    static func rawLineCount(of url: URL) -> Int {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return 0 }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).count
    }

    /// 首行是不是新格式的会话头(type: "session"):已转换的文件在幂等重跑时静默跳过。
    static func looksLikeEventLogFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64 * 1024), !data.isEmpty else { return false }
        let firstLine = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first ?? data
        guard let value = SessionCore.JSONValue.parse(String(decoding: firstLine, as: UTF8.self)) else { return false }
        return value["type"]?.stringValue == "session"
    }
}
