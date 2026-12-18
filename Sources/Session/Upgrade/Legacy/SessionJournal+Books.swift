import Foundation
import AgentCore

// 盘上的各本账(ADR-0032):当前这本,加上「重新开始」与切回旧对话归档的旧账。一本账由它最新一段(头)沿 continuation
// 往前的若干段组成;归档关系记在新账第一段(`ledger-restart`)与切回后的第一段(`ledger-resume`)上。

/// 一本账在盘上的几段
struct LedgerBook: Sendable, Equatable {
    /// 最新一段的会话 id
    let head: String
    /// 这本的各段(从新到旧,只看各段开头的接续行,不整段读)
    let segmentIDs: [String]
}

extension SessionJournal {
    /// 盘上找得到的各本账:第一本是当前这本(最新一段所在),其余是归档的,按发现先后(从近到远)。
    /// 切回过的旧账,当时的头成了新一本中间的一段——那样的「旧前缀」不单列(它的内容都在新的那本里)
    func ledgerBooks(maxFiles: Int = 100_000) -> [LedgerBook] {
        guard let newest = newestAgentSegment() else { return [] }
        var books: [LedgerBook] = []
        var queue = [newest.id]
        var heads = Set<String>()
        var budget = maxFiles
        while !queue.isEmpty, budget > 0 {
            let head = queue.removeFirst()
            guard heads.insert(head).inserted else { continue }
            let (ids, archived) = scanBook(from: head, limit: budget)
            budget -= ids.count
            guard !ids.isEmpty else { continue }
            books.append(LedgerBook(head: head, segmentIDs: ids))
            queue += archived
        }
        let inner = Set(books.flatMap { $0.segmentIDs.dropFirst() })
        return books.enumerated().filter { $0.offset == 0 || !inner.contains($0.element.head) }.map(\.element)
    }

    /// 从头一段沿接续行往前列出这本的段,顺带收集途中记下的归档(重新开始、切回)。只读各段开头几行
    func scanBook(from head: String, limit: Int) -> (ids: [String], archived: [String]) {
        var ids: [String] = []
        var archived: [String] = []
        var next: String? = head
        let decoder = JSONDecoder()
        while let id = next, ids.count < limit, Self.isWellFormedID(id), !ids.contains(id), let text = Self.head(of: fileURL(for: id)) {
            ids.append(id)
            next = nil
            for line in text.split(separator: "\n").prefix(8) {
                guard let parsed = try? decoder.decode(JournalLine.self, from: Data(line.utf8)) else { continue }
                switch parsed.entry {
                case .continuation(let c): next = c.from
                case .ledgerRestart(let r): archived += [r.archived].compactMap { $0 }
                case .ledgerResume(let r):
                    archived += [r.archived].compactMap { $0 }
                    next = r.resumed
                default: break
                }
                if case .item = parsed.entry { break }
                if case .ledgerRecord = parsed.entry { break }
                if next != nil { break }
            }
        }
        return (ids, archived)
    }
}
