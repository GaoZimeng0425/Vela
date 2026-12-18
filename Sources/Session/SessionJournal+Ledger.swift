import Foundation
import AgentCore

// 重启重建主 Agent 的账(ADR-0024 4.8;修订 ADR-0020 第 3 条):沿 `continuation` 把一条链上的记录文件读全,
// 按落盘的账序号原样拼回,不重新编号——短版里的「完整内容见 #N」跨重启有效。

/// 重启时从会话记录拼回的主 Agent 那一本长期会话(ADR-0024 4.3、4.8;修订 ADR-0020 第 3 条)。
public struct RestoredLedger: Sendable, Equatable {
    /// 最新一段的会话 id(下一次运行的记录文件接在它之后)
    public let sessionId: String
    /// 内存里的账:按账序号拼回,只留模型视图要用的那段(`MainAgentRunner.memoryLedger`:丢掉视图下界之前的前缀、剥离截图)。
    /// 更早的条目仍在会话记录里,按需读(`readWholeLedger`)
    public let conversation: Conversation
    public let endedAt: TimeInterval
    public let grantedRuleIDs: Set<String>
    /// 最新一次运行里进了收件口却没被读走的输入(重启后标「未处理」,不自动跑;ADR-0024 4.4 第 9 条)
    public let unreadInputs: [JournalEntry.InboxNote]
    /// 账上已有、会话记录里还没有的条目:中途退出时卡在工具调用与结果之间,重启给它补的「已取消」结果(或作废调用的替换)。
    /// 已经接在 `conversation` 末尾;下一次运行开头补记进会话记录
    public let unjournaledEntries: [LedgerEntry]
}

extension SessionJournal {
    /// 重启拼回账(读一遍主链上要用的段,见 `loadMainLedger`)。
    public func restoreLedger(maxFiles: Int = 100_000) -> RestoredLedger? {
        loadMainLedger(maxFiles: maxFiles).map(restoreLedger(from:))
    }

    /// 从读好的主链段拼回账。与运行期一致:一次运行里各轮(含出错、被拒、打断的那一轮)已入账的部分都在账上,
    /// 所以不按收尾结局挑。
    public func restoreLedger(from load: MainLedgerSegments) -> RestoredLedger {
        let chain = load.segments
        let newest = chain[chain.count - 1]
        let rebuilt = Self.rebuild(chain)
        let ended = newest.end?.timestamp ?? load.newestLines.last?.timestamp ?? now()
        return RestoredLedger(
            sessionId: newest.id,
            conversation: MainAgentRunner.memoryLedger(rebuilt.conversation),
            endedAt: ended.timeIntervalSince1970,
            grantedRuleIDs: Set(newest.end?.grantedRules ?? []),
            unreadInputs: Self.merging(Self.unreadInputs(of: chain), load.orphanNotes),
            unjournaledEntries: rebuilt.unjournaledEntries)
    }

    /// 按需读整本账(复原早先的请求):主链上还在盘上的段全读,不丢前缀。翻记录查账不拼账,逐段扫(`searchLedgers`)
    public func readWholeLedger() -> Conversation? {
        loadMainLedger(neededOnly: false).map { Self.rebuild($0.segments).conversation }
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
            DebugLog.write("旧格式记录 \(legacy.count) 条接不到账序号 #\(firstSeq) 之前,只留最近 \(firstSeq - 1) 条")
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
                    DebugLog.write("会话记录里账序号 #\(entry.seq) 不在 #\(last.seq) 之后,丢弃这一条")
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
    struct ParsedSession: Sendable {
        var id = ""
        var kind: SessionKind?
        /// 重新开始另起的新账第一段(拼账读到这里为止)
        var restartsLedger = false
        /// 切回旧对话后的第一段(沿 `continues` 接到切回的那本;拼账照常读下去)
        var resumesLedger = false
        /// 重新开始 / 切回时归档的那本账最新一段
        var archived: String?
        /// 接的上一段是同一次运行里压缩换段前的那段
        var continuesSameRun = false
        var continues: String?
        /// 旧格式的条目(没有账序号)
        var legacyItems: [ConversationItem] = []
        /// 新格式的账条目(带账序号,按落盘顺序)
        var ledger: [LedgerEntry] = []
        var end: (timestamp: Date, grantedRules: [String], outcome: JournalEntry.SessionEnd.Outcome)?
        /// 收件旁注(按进格先后;同一 id 只算第一条)与被读走(或手动停止作废)的 id
        var notes: [JournalEntry.InboxNote] = []
        var readInputIDs: Set<String> = []

        /// 账上有东西(旧格式条目,或任何带账序号的一条——崩溃落在新段的压缩记录中间也算)
        var hasLedger: Bool {
            !legacyItems.isEmpty || !ledger.isEmpty
        }

        /// 新开一本(重新开始)或换一本(切回旧对话)的第一段:账上没条目也算最新一段的候选
        var startsBook: Bool { restartsLedger || resumesLedger }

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
            case .ledgerResume(let resume):
                parsed.resumesLedger = true
                parsed.archived = resume.archived
                parsed.continues = resume.resumed
            case .inboxNote(let note): parsed.notes.append(note)
            case .inboxDiscard(let discard): parsed.readInputIDs.insert(discard.id)
            case .sessionEnd(let end): parsed.end = (line.timestamp, end.grantedRules, end.outcome)
            default: break
            }
        }
        return parsed
    }

    /// 两份未读合在一起(同一 id 只留先出现的)
    static func merging(_ unread: [JournalEntry.InboxNote], _ more: [JournalEntry.InboxNote]) -> [JournalEntry.InboxNote] {
        var seen = Set<String>()
        return (unread + more).filter { seen.insert($0.id).inserted }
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

    /// 中途退出可能卡在工具调用与结果之间,给没有结果的调用收口(工单 13 同款配对),否则模型接口会拒收孤立的工具调用。
    /// 「有没有结果」按位置判:只看紧跟这条回复的那一串工具结果——调用 id 不保证全局唯一(视图下界之前的旧调用
    /// 不在去重的种子里,新调用可能与它同 id),按全局 id 判会把新的悬空调用当成已有结果:
    /// - 调用所在的回复后面只有工具结果(正常的中途退出):在账尾补「已取消」结果,紧跟着这一批结果;
    /// - 后面已经夹了别的条目(记录分叉、坏行),或紧跟的结果里有不属于这条回复的(同样是分叉):补在账尾就不紧跟调用了
    ///   (或接在孤立的结果后面),照样被拒收——不补,改追加一条替换,把这几个调用从模型视图里的那条回复上拿掉
    ///   (原样投影不变),并打调试日志当账面警告;不属于它的结果由 `coverOrphanResults` 盖掉;
    /// - 回复已不在模型视图里(被检查点盖住):不用管。
    /// 交回追加的条目(下一次运行开头补记进会话记录)。
    static func closeDanglingCalls(_ conversation: inout Conversation) -> [LedgerEntry] {
        let firstNew = conversation.nextSeq
        let appended = conversation.entries.compactMap { entry -> (seq: Int, item: ConversationItem)? in
            guard case .item(let item, .append) = entry.kind else { return nil }
            return (entry.seq, item)
        }
        let inView = Set(conversation.modelViewSeqs)
        var fillers: [ConversationItem] = []
        for (index, slot) in appended.enumerated() {
            guard case .assistant(let message) = slot.item else { continue }
            let following = appended[(index + 1)...].prefix { if case .toolResult = $0.item { true } else { false } }
            let answered = Set(following.compactMap { slot -> String? in
                if case .toolResult(let callID, _, _) = slot.item { callID } else { nil }
            })
            let dangling = message.calls.filter { !answered.contains($0.id) }
            // 回复已被检查点盖住:模型看不到这些调用,补结果反倒在视图里留下孤立的结果
            guard !dangling.isEmpty, inView.contains(slot.seq) else { continue }
            let onlyResultsAfter = index + 1 + following.count == appended.count
            let foreign = !answered.isSubset(of: message.calls.map(\.id))
            if onlyResultsAfter, !foreign {
                fillers += dangling.map { .toolResult(callID: $0.id, name: $0.name, result: .failure("已取消:会话中途退出")) }
            } else {
                DebugLog.write("账面警告:回复 #\(slot.seq) 的调用 \(dangling.map(\.id)) 没有结果、后面已有别的条目;"
                              + "不补结果,改由替换把它们从模型视图里拿掉")
                let kept = message.calls.filter { answered.contains($0.id) }
                let text = message.text.isEmpty ? "〔这里的工具调用因会话中途退出而作废〕" : message.text
                do {
                    try conversation.appendReplacement(.assistant(AssistantMessage(text: text, calls: kept, reasoning: message.reasoning)), covering: [slot.seq])
                } catch {
                    DebugLog.write("账面警告:作废调用的替换入账被拒:\(error)")
                }
            }
        }
        for filler in fillers { conversation.append(filler) }
        coverOrphanResults(&conversation)
        return conversation.entries.filter { $0.seq >= firstNew }
    }

    /// 与悬空调用对称:模型视图里前面找不到对应调用的工具结果(回复那行坏了、记录分叉),模型接口同样拒收。
    /// 按位置判:一串工具结果属于它前面最近的那条回复(观察不打断这一串,用户输入打断);结果的调用 id 不在那条回复的
    /// 调用里就是孤立的。孤立的结果各追加一条只盖它的替换(一句说明,原样投影不变),并打调试日志当账面警告。
    /// 孤立结果夹在一串里时,这串里它之后的结果被说明隔开、也接不上回复了,一并盖掉;那条回复上没拿到结果的调用
    /// 改追加替换拿掉(同悬空调用的第二种情况);没有可拿掉的调用(回复本来就没调用、或调用都拿到了结果)就不追加。
    /// 前提:正常写账时一条回复的工具结果连着写完才轮到观察,观察不会夹在一串结果中间;所以这里把观察当透明的
    /// (不打断、也不算孤立),`closeDanglingCalls` 则把夹了观察的当成「后面已有别的条目」走替换
    static func coverOrphanResults(_ conversation: inout Conversation) {
        var items: [Int: ConversationItem] = [:]
        for entry in conversation.entries { if let item = entry.item { items[entry.seq] = item } }
        var reply: (seq: Int, message: AssistantMessage)?
        var answered = Set<String>()
        var broken = false
        var orphans: [Int] = []
        var trimmed: [(seq: Int, message: AssistantMessage)] = []
        func closeRun() {
            if broken, let reply {
                let kept = reply.message.calls.filter { answered.contains($0.id) }
                if kept.count < reply.message.calls.count {
                    trimmed.append((reply.seq, AssistantMessage(text: reply.message.text, calls: kept, reasoning: reply.message.reasoning)))
                }
            }
            reply = nil
            answered = []
            broken = false
        }
        for seq in conversation.modelViewSeqs {
            switch items[seq] {
            case .assistant(let message)?:
                closeRun()
                reply = (seq, message)
            case .toolResult(let callID, _, _)?:
                if !broken, let reply, reply.message.calls.contains(where: { $0.id == callID }) {
                    answered.insert(callID)
                } else {
                    orphans.append(seq)
                    if reply != nil { broken = true }
                }
            case .user?:
                closeRun()
            default:
                break
            }
        }
        closeRun()
        guard !orphans.isEmpty else { return }
        DebugLog.write("账面警告:工具结果 \(orphans.map { "#\($0)" }) 前面找不到对应的调用;改由替换把它们从模型视图里拿掉")
        for (seq, message) in trimmed {
            let text = message.text.isEmpty && message.calls.isEmpty ? "〔这里的工具调用因记录损坏而作废〕" : message.text
            do {
                try conversation.appendReplacement(.assistant(AssistantMessage(text: text, calls: message.calls, reasoning: message.reasoning)), covering: [seq])
            } catch {
                DebugLog.write("账面警告:拿掉接不上结果的调用的替换入账被拒:\(error)")
            }
        }
        for seq in orphans {
            do {
                try conversation.appendReplacement(.user("〔这里的一条工具结果找不到对应的调用(记录损坏),已作废〕"), covering: [seq])
            } catch {
                DebugLog.write("账面警告:孤立工具结果的替换入账被拒:\(error)")
            }
        }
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
