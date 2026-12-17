import Foundation
import AgentCore

// 账上不是会话条目的几类记录怎么落盘(ADR-0024 4.8 第 6、9 条;修订 ADR-0020 第 2 条):
// 一行一条,公共字段之外平铺 `ledgerSeq` 与记录本身的字段;`type` 区分种类。

extension JournalEntry {
    static let ledgerRecordTypes: Set<String> = ["compaction-start", "compaction-summary", "compaction-end", "request"]

    private enum LedgerKeys: String, CodingKey { case ledgerSeq }

    /// 账条目种类 → 记录类型名(会话条目不走这里,走 `item`,给出的名字只为穷尽)。
    static func ledgerRecordType(_ kind: LedgerEntry.Kind) -> String {
        switch kind {
        case .compactionStart: "compaction-start"
        case .compactionSummary: "compaction-summary"
        case .compactionEnd: "compaction-end"
        case .request: "request"
        case .item: "item"
        }
    }

    static func encodeLedgerRecord(_ entry: LedgerEntry, to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: LedgerKeys.self)
        try c.encode(entry.seq, forKey: .ledgerSeq)
        switch entry.kind {
        case .compactionStart(let p): try p.encode(to: encoder)
        case .compactionSummary(let p): try p.encode(to: encoder)
        case .compactionEnd(let p): try p.encode(to: encoder)
        case .request(let p): try p.encode(to: encoder)
        case .item:
            throw EncodingError.invalidValue(entry, .init(codingPath: encoder.codingPath, debugDescription: "会话条目要走 item 行"))
        }
    }

    static func decodeLedgerRecord(type: String, from decoder: Decoder) throws -> LedgerEntry {
        let seq = try decoder.container(keyedBy: LedgerKeys.self).decode(Int.self, forKey: .ledgerSeq)
        let kind: LedgerEntry.Kind
        switch type {
        case "compaction-start": kind = .compactionStart(try .init(from: decoder))
        case "compaction-summary": kind = .compactionSummary(try .init(from: decoder))
        case "compaction-end": kind = .compactionEnd(try .init(from: decoder))
        default: kind = .request(try .init(from: decoder))
        }
        return LedgerEntry(seq: seq, kind: kind)
    }

    /// 账上的一条 → 记录行:会话条目(含替换条目)走 `item`,其余走 `ledgerRecord`。
    static func ledger(_ entry: LedgerEntry) -> JournalEntry {
        guard case .item(let item, let mark) = entry.kind else { return .ledgerRecord(entry) }
        return .item(ItemRecord(item: item, ledgerSeq: entry.seq, mark: mark == .append ? nil : mark,
                                requestStamp: entry.requestStamp, hook: entry.hook,
                                usage: entry.usage, interrupted: entry.interrupted))
    }
}
