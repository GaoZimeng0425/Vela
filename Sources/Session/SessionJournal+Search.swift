import Foundation
import AgentCore

// 翻记录查账(ADR-0024 4.9 第 3 条):按字面在主 Agent 的账上找。逐段流式扫、不拼账——从最新一段沿 continuation 往前,
// 碰到「重新开始」的新账第一段就接着扫它归档的那本旧账;碰到切回旧对话的那一段,接着扫切回的那本,
// 它归档的那本排到后面扫。每一路段按时间从新到旧,扫到整段早于时间范围就停这一路。

/// 账上字面对得上的一条
public struct LedgerHit: Sendable, Equatable {
    /// 第几本账:0 = 当前这本,1 = 最近一次「重新开始」归档的那本,依次往前
    public let book: Int
    public let seq: Int
    /// 落盘时刻(内存里还没落盘的为 nil)
    public let at: Date?
    public let text: String

    public init(book: Int, seq: Int, at: Date?, text: String) {
        self.book = book
        self.seq = seq
        self.at = at
        self.text = text
    }
}

/// 一次查账的结果
public struct LedgerSearchResult: Sendable, Equatable {
    /// 对得上的条目(按时间从旧到新,最多 `limit` 条)
    public let hits: [LedgerHit]
    /// 当前这本账在盘上的最大账序号(最新一段里的;盘上还没有为 nil)。内存里序号比它大的才是还没落盘的
    public let newestSeq: Int?
    /// 链上有段在盘上却读不出(坏文件、空文件),结果可能不全。段不在了(按保留期清掉)不算:那就是链头
    public let incomplete: Bool

    public init(hits: [LedgerHit], newestSeq: Int?, incomplete: Bool) {
        self.hits = hits
        self.newestSeq = newestSeq
        self.incomplete = incomplete
    }
}

extension SessionJournal {
    /// 账上字面对得上的条目:原样投影里的(append 起源)、时间在 `range` 内,跳过 `skippingTools` 这些工具的结果
    /// (翻记录自己的结果,免得越翻越多)。取最新的 `limit` 条,按时间从旧到新。`isCancelled` 每读一段之前看一次,
    /// 为真就停、交回已找到的。`continuation` / `archived` 指回已读过的段(自指、成环的坏链)时停在那里,不重复读
    public func searchLedgers(_ query: String, in range: DateInterval, skippingTools: Set<String> = [], limit: Int = 10,
                              maxFiles: Int = 100_000, isCancelled: () -> Bool = { false }) -> LedgerSearchResult {
        guard let newest = newestAgentSegment() else { return LedgerSearchResult(hits: [], newestSeq: nil, incomplete: false) }
        let newestSeq = newest.lines.compactMap { Self.ledgerEntry($0)?.seq }.max()
        guard !query.isEmpty else { return LedgerSearchResult(hits: [], newestSeq: newestSeq, incomplete: false) }
        var incomplete = false
        var hits: [LedgerHit] = []
        var seen = Set<[Int]>()
        var visited = Set<String>()
        // 要读的段:切回旧对话的那一段分两路(接着读切回的那本,另把它归档的那本排到后面读),所以排成队
        var queue: [(id: String, book: Int, lines: [JournalLine]?)] = [(newest.parsed.id, 0, newest.lines)]
        var books = 0
        var otherBooks: Set<String>?  // 各本能接上的段(第一次遇到缺段时才数):断链判断只看同一本的
        while !queue.isEmpty, visited.count < maxFiles, !isCancelled() {
            let (id, book, preloaded) = queue.removeFirst()
            guard visited.insert(id).inserted else { continue }
            let url = fileURL(for: id)
            guard let lines = preloaded ?? (try? Self.readLines(url)), let parsed = Self.parse(lines, id: id) else {
                // 段在却读不出(坏文件、空文件):更早的接不上了,交回已找到的并标明不全。
                // 段不在了:按保留期从最旧的清起的,链在这里到头,不算不全;但盘上若还有比它更早、又落在查询范围里的主 Agent 账段,
                // 说明不是保留期清的(手删、读的时候被删),链断在中间,照样标不全
                // 更早的段若是别的本里接得上的(切回后各本的段交错排在盘上),不算这本断链
                if incomplete || preloaded != nil || FileManager.default.fileExists(atPath: url.path) {
                    incomplete = true
                } else {
                    let reachable = otherBooks ?? Set(ledgerBooks(maxFiles: maxFiles).flatMap(\.segmentIDs))
                    otherBooks = reachable
                    incomplete = hasOlderAgentSegment(than: id, endingAfter: range.start, excluding: reachable, isCancelled: isCancelled)
                }
                continue
            }
            for line in lines where range.contains(line.timestamp) {
                guard let entry = Self.ledgerEntry(line), case .item(let item, .append) = entry.kind,
                      let text = Self.searchableText(item, skipping: skippingTools),
                      text.localizedCaseInsensitiveContains(query), seen.insert([book, entry.seq]).inserted else { continue }
                hits.append(LedgerHit(book: book, seq: entry.seq, at: line.timestamp, text: text))
            }
            // 段按时间从新到旧:这段开头已早于范围,更早的段整段都在范围外
            if let first = lines.first?.timestamp, first < range.start { continue }
            if let archived = parsed.archived, parsed.startsBook {
                books += 1
                queue.append((archived, books, nil))
            }
            if !parsed.restartsLedger, let from = parsed.continues { queue.insert((from, book, nil), at: 0) }
        }
        let newestFirst = hits.sorted { ($0.at ?? .distantFuture, $0.book, $0.seq) < ($1.at ?? .distantFuture, $1.book, $1.seq) }
        return LedgerSearchResult(hits: Array(newestFirst.suffix(limit)), newestSeq: newestSeq, incomplete: incomplete)
    }

    /// 盘上有没有文件名排在 `id` 之前(开场更早)、最后一行不早于 `start` 的主 Agent 账段。
    /// 从紧挨着它的往前找,遇到第一份主 Agent 账段就定(再早的结束得更早);干活 Agent 的记录只读开场行就跳过
    /// 最多看 `olderSegmentProbeLimit` 份(紧挨着的那些):看满了还没遇到主 Agent 账段,按可能不全报(true)。
    /// `isCancelled`(同 searchLedgers 的)每看一份之前查一次,这一轮被停止就不再往下看、不报不全。
    /// `excluding`:别的本里接得上的段,跳过(不是这本断下来的)
    func hasOlderAgentSegment(than id: String, endingAfter start: Date, excluding: Set<String> = [],
                              isCancelled: () -> Bool) -> Bool {
        let older = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }
            .map { String($0.dropLast(".jsonl".count)) }
            .filter { $0 < id && !excluding.contains($0) }
            .sorted(by: >)
        for candidate in older.prefix(Self.olderSegmentProbeLimit) {
            guard !isCancelled() else { return false }
            let url = fileURL(for: candidate)
            guard let first = Self.firstLine(url), case .sessionStart(let opening) = first.entry, opening.kind == .agent,
                  let lines = try? Self.readLines(url), let parsed = Self.parse(lines, id: candidate),
                  parsed.hasLedger || parsed.startsBook else { continue }
            return (lines.last?.timestamp ?? .distantPast) >= start
        }
        return older.count > Self.olderSegmentProbeLimit
    }

    /// 断链判断往前找主 Agent 账段时最多看几份(干活 Agent 的记录只读开场行,一份很快)
    static let olderSegmentProbeLimit = 200

    /// 一行里的账条目(新格式的条目行与账记录行)
    static func ledgerEntry(_ line: JournalLine) -> LedgerEntry? {
        switch line.entry {
        case .item(let record): record.ledgerEntry
        case .ledgerRecord(let entry): entry
        default: nil
        }
    }

    /// 查账时一个条目的文字:用户的话、回复正文、「工具名:结果」;观察与 `skipping` 里的工具结果不算
    public static func searchableText(_ item: ConversationItem, skipping: Set<String> = []) -> String? {
        switch item {
        case .user(let said): said
        case .assistant(let message): message.text
        case .toolResult(_, let name, let result): skipping.contains(name) ? nil : "\(name):\(result.detail)"
        case .observation: nil
        }
    }
}
