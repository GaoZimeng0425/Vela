import Foundation
import AgentCore

// 重启重建主 Agent 的账(ADR-0024 4.8;修订 ADR-0020 第 3 条):沿 `continuation` 把一条链上的记录文件读全,
// 按落盘的账序号原样拼回,不重新编号——短版里的「完整内容见 #N」跨重启有效。

/// 重启时从会话记录拼回的主 Agent 那一本长期会话(ADR-0024 4.3、4.8;修订 ADR-0020 第 3 条)。
public struct RestoredLedger: Sendable, Equatable {
    /// 最新一段的会话 id(下一次运行的记录文件接在它之后)
    public let sessionId: String
    /// 整条链拼回的账(按账序号;旧格式的记录按位置补编号)
    public let conversation: Conversation
    public let endedAt: TimeInterval
    public let grantedRuleIDs: Set<String>
    /// 最新一场里进了收件口却没被读走的输入(重启后标「未处理」,不自动跑;ADR-0024 4.4 第 9 条)
    public let unreadInputs: [JournalEntry.InboxNote]
    /// 账上已有、会话记录里还没有的条目:中途退出时卡在工具调用与结果之间,重启给它补的「已取消」结果。
    /// 已经接在 `conversation` 末尾;下一次运行开头补记进会话记录
    public let unjournaledEntries: [LedgerEntry]
}

extension SessionJournal {
    /// 重启拼回整本账:最新一段有账的 Agent 记录 + 沿 continuation 往前拼到链头(或已被清理的那一段)。
    /// 与运行期一致:一场里各轮(含出错、被拒、打断的那一轮)已入账的部分都在账上,所以不按收尾结局挑。
    /// 没有日志条目的(开麦失败、收音失败、没听到内容)照旧跳过。
    public func restoreLedger(maxFiles: Int = 100_000) -> RestoredLedger? {
        guard let (lines, chain) = mainAgentChain(maxFiles: maxFiles), let newest = chain.last else { return nil }
        let rebuilt = Self.rebuild(chain)
        let ended = newest.end?.timestamp ?? lines.last?.timestamp ?? now()
        return RestoredLedger(
            sessionId: newest.id,
            conversation: rebuilt.conversation,
            endedAt: ended.timeIntervalSince1970,
            grantedRuleIDs: Set(newest.end?.grantedRules ?? []),
            unreadInputs: Self.unreadInputs(of: chain),
            unjournaledEntries: rebuilt.unjournaledEntries)
    }

    /// 主 Agent 的那条链(从旧到新)与最新一场的全部行:最新一场有账的 Agent 会话,沿 continuation 往前读到头。
    func mainAgentChain(maxFiles: Int = 100_000) -> (newestLines: [JournalLine], chain: [ParsedSession])? {
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }
            .map { String($0.dropLast(".jsonl".count)) }
            .sorted(by: >)
        var index = 0
        while index < ids.count {
            // 同一秒里开的几场,文件名只差随机后缀、排不出先后:一起读,取账序号最大的那场(旧格式按文件名)
            let second = ids[index].prefix(15)
            let group = ids[index...].prefix { $0.prefix(15) == second }
            index += group.count
            let candidates = group.compactMap { id -> (lines: [JournalLine], parsed: ParsedSession)? in
                guard let lines = try? Self.readLines(fileURL(for: id)), let parsed = Self.parse(lines, id: id),
                      parsed.kind == .agent, parsed.hasLedger || parsed.restartsLedger else { return nil }
                return (lines, parsed)
            }
            // 被同组别的文件接上(continuation)或归档(重新开始)的那个更旧,先排除;剩下的取账序号最大的
            let superseded = Set(candidates.flatMap { [$0.parsed.continues, $0.parsed.archived].compactMap { $0 } })
            guard let newest = candidates.filter({ !superseded.contains($0.parsed.id) }).max(by: {
                ($0.parsed.ledger.last?.seq ?? 0, $0.parsed.id) < ($1.parsed.ledger.last?.seq ?? 0, $1.parsed.id)
            }) else { continue }
            return (newest.lines, agentChain(endingWith: newest.parsed, maxFiles: maxFiles))
        }
        return nil
    }

    /// 沿 continuation 往前读,交回从旧到新的一串(读不到的那一场即链头;防环)。
    func agentChain(endingWith newest: ParsedSession, maxFiles: Int) -> [ParsedSession] {
        var chain = [newest]
        var visited = Set<String>()
        var previous = newest.continues
        while !chain[chain.count - 1].restartsLedger, let from = previous, chain.count < maxFiles, visited.insert(from).inserted,
              let earlier = (try? Self.readLines(fileURL(for: from))).flatMap({ Self.parse($0, id: from) }) {
            chain.append(earlier)
            previous = earlier.continues
        }
        return chain.reversed()
    }

    /// 从旧到新的一串记录拼回账,交回账与补的「已取消」结果(已接在账尾)。
    ///
    /// - 新格式(带账序号)的条目按序号原样拼;序号不严格递增的(坏行)丢弃并打调试日志。
    /// - 旧格式(第 3 步之前,没有账序号)的条目接在第一份新格式记录之前,按「它的首个账序号 − 1」往回倒数编号——
    ///   与升级那次运行期的编号一致,旧文件被清掉一部分也不错位。倒数到小于 1(记录被改过、对不上)时,
    ///   只留能编上号的最近那些,更早的丢弃并打调试日志。整条链都是旧格式时从 1 编起。
    static func rebuild(_ chain: [ParsedSession]) -> ChainRebuild {
        let firstNew = chain.firstIndex { !$0.ledger.isEmpty } ?? chain.endIndex
        var legacy = chain[..<firstNew].flatMap { $0.legacyItems + danglingResults($0.legacyItems) }
        let recorded = chain[firstNew...].flatMap(\.ledger)
        let firstSeq = recorded.first?.seq ?? (legacy.count + 1)
        if firstSeq - legacy.count < 1 {
            AgentFlow.dbg("旧格式记录 \(legacy.count) 条接不到账序号 #\(firstSeq) 之前,只留最近 \(firstSeq - 1) 条")
            legacy = Array(legacy.suffix(max(0, firstSeq - 1)))
            // 截掉之后不以工具结果开头(它的调用被截掉了,孤立的结果模型接口会拒收)
            while case .toolResult = legacy.first { legacy.removeFirst() }
        }
        let start = firstSeq - legacy.count
        var entries = legacy.enumerated().map { LedgerEntry(seq: start + $0.offset, kind: .item($0.element, .append)) }
        // 每个文件各占哪些账序号(清理按文件段判):旧格式按上面的编号从后往前分回各自的文件
        var seqsByFile = chain.map { _ in [Int]() }
        var legacyLeft = legacy.count
        for index in chain[..<firstNew].indices.reversed() {
            let count = min(legacyLeft, chain[index].legacyItems.count + danglingResults(chain[index].legacyItems).count)
            legacyLeft -= count
            seqsByFile[index] = Array((start + legacyLeft)..<(start + legacyLeft + count))
        }
        for index in chain[firstNew...].indices {
            for entry in chain[index].ledger {
                if let last = entries.last, entry.seq <= last.seq {
                    AgentFlow.dbg("会话记录里账序号 #\(entry.seq) 不在 #\(last.seq) 之后,丢弃这一条")
                    continue
                }
                entries.append(entry)
                seqsByFile[index].append(entry.seq)
            }
        }
        var conversation = (try? Conversation(entries: entries)) ?? Conversation()
        let closing = closeDanglingCalls(&conversation)
        return ChainRebuild(conversation: conversation, unjournaledEntries: closing, seqsByFile: seqsByFile)
    }

    /// 拼回的账:账本身、补的「已取消」结果(已接在账尾)、链上每个文件各占哪些账序号(与链同序)。
    struct ChainRebuild {
        let conversation: Conversation
        let unjournaledEntries: [LedgerEntry]
        let seqsByFile: [[Int]]
    }

    /// 一场记录读出来的样子。
    struct ParsedSession {
        var id = ""
        var kind: SessionKind?
        /// 重新开始另起的新账第一段(拼账读到这里为止)
        var restartsLedger = false
        /// 重新开始时归档的旧账最新一段
        var archived: String?
        /// 接的上一段是同一次运行里压缩换段前的那段
        var continuesSameRun = false
        var continues: String?
        /// 旧格式的条目(没有账序号)
        var legacyItems: [ConversationItem] = []
        /// 新格式的账条目(带账序号,按落盘顺序)
        var ledger: [LedgerEntry] = []
        var end: (timestamp: Date, grantedRules: [String], outcome: JournalEntry.SessionEnd.Outcome)?
        /// 收件旁注(按进格先后;同一 id 只算第一条)与被读走的 id
        var notes: [JournalEntry.InboxNote] = []
        var readInputIDs: Set<String> = []

        /// 账上有东西(旧格式条目,或任何带账序号的一条——崩溃落在新段的压缩记录中间也算)
        var hasLedger: Bool {
            !legacyItems.isEmpty || !ledger.isEmpty
        }

        /// 有旁注、没有条目:还没读(崩溃或被停止作废;ADR-0024 4.4 第 9 条)
        var unread: [JournalEntry.InboxNote] {
            var seen = Set<String>()
            return notes.filter { !readInputIDs.contains($0.id) && seen.insert($0.id).inserted }
        }
    }

    static func parse(_ lines: [JournalLine], id: String = "") -> ParsedSession? {
        guard !lines.isEmpty else { return nil }
        var parsed = ParsedSession()
        parsed.id = id
        for line in lines {
            switch line.entry {
            case .sessionStart(let start): parsed.kind = start.kind
            case .continuation(let c):
                parsed.continues = c.from
                parsed.continuesSameRun = c.sameRun
            case .item(let record):
                if let entry = record.ledgerEntry {
                    parsed.ledger.append(entry)
                } else {
                    parsed.legacyItems.append(record.item)
                }
                if let id = record.inboxId { parsed.readInputIDs.insert(id) }
            case .ledgerRecord(let entry): parsed.ledger.append(entry)
            case .ledgerRestart(let restart):
                parsed.restartsLedger = true
                parsed.archived = restart.archived
            case .inboxNote(let note): parsed.notes.append(note)
            case .sessionEnd(let end): parsed.end = (line.timestamp, end.grantedRules, end.outcome)
            default: break
            }
        }
        return parsed
    }

    /// 最新一次运行里进了收件口却没被读走的输入:这次运行压缩换过段的话,几段的旁注与读走记录合在一起看。
    static func unreadInputs(of chain: [ParsedSession]) -> [JournalEntry.InboxNote] {
        guard var index = chain.indices.last else { return [] }
        while index > chain.startIndex, chain[index].continuesSameRun { index -= 1 }
        var run = ParsedSession()
        for segment in chain[index...] {
            run.notes += segment.notes
            run.readInputIDs.formUnion(segment.readInputIDs)
        }
        return run.unread
    }

    /// 中途退出可能卡在工具调用与结果之间,给没有结果的调用收口(工单 13 同款配对),否则模型接口会拒收孤立的工具调用:
    /// - 调用所在的回复后面只有工具结果(正常的中途退出):在账尾补「已取消」结果,紧跟着这一批结果;
    /// - 后面已经夹了别的条目(记录分叉、坏行):补在账尾就不紧跟调用了,照样被拒收——不补,改追加一条替换,
    ///   把这几个调用从模型视图里的那条回复上拿掉(原样投影不变),并打调试日志当账面警告;
    /// - 回复已不在模型视图里(被检查点盖住):不用管。
    /// 交回追加的条目(下一次运行开头补记进会话记录)。
    static func closeDanglingCalls(_ conversation: inout Conversation) -> [LedgerEntry] {
        let firstNew = conversation.nextSeq
        let appended = conversation.entries.compactMap { entry -> (seq: Int, item: ConversationItem)? in
            guard case .item(let item, .append) = entry.kind else { return nil }
            return (entry.seq, item)
        }
        var answered = Set<String>()
        for slot in appended { if case .toolResult(let callID, _, _) = slot.item { answered.insert(callID) } }
        let inView = Set(conversation.modelViewSeqs)
        var fillers: [ConversationItem] = []
        for (index, slot) in appended.enumerated() {
            guard case .assistant(let message) = slot.item else { continue }
            let dangling = message.calls.filter { !answered.contains($0.id) }
            guard !dangling.isEmpty else { continue }
            let onlyResultsAfter = appended[(index + 1)...].allSatisfy { if case .toolResult = $0.item { true } else { false } }
            if onlyResultsAfter {
                fillers += dangling.map { .toolResult(callID: $0.id, name: $0.name, result: .failure("已取消:会话中途退出")) }
            } else if inView.contains(slot.seq) {
                AgentFlow.dbg("账面警告:回复 #\(slot.seq) 的调用 \(dangling.map(\.id)) 没有结果、后面已有别的条目;"
                              + "不补结果,改由替换把它们从模型视图里拿掉")
                let kept = message.calls.filter { answered.contains($0.id) }
                let text = message.text.isEmpty ? "〔这里的工具调用因会话中途退出而作废〕" : message.text
                do {
                    try conversation.appendReplacement(.assistant(AssistantMessage(text: text, calls: kept)), covering: [slot.seq])
                } catch {
                    AgentFlow.dbg("账面警告:作废调用的替换入账被拒:\(error)")
                }
            }
        }
        for filler in fillers { conversation.append(filler) }
        return conversation.entries.filter { $0.seq >= firstNew }
    }

    /// 旧格式(没有账序号)的一场里没有结果的调用:补「已取消」结果(读的时候补,不另记)。
    static func danglingResults(_ items: [ConversationItem]) -> [ConversationItem] {
        var answered = Set<String>()
        var pending: [ToolCall] = []
        for item in items {
            switch item {
            case .assistant(let message): pending += message.calls
            case .toolResult(let callID, _, _): answered.insert(callID)
            default: break
            }
        }
        return pending.filter { !answered.contains($0.id) }.map {
            .toolResult(callID: $0.id, name: $0.name, result: .failure("已取消:会话中途退出"))
        }
    }
}
