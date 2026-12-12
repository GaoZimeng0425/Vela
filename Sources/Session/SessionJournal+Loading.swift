import Foundation
import AgentCore

// 读主 Agent 那条链(ADR-0024 4.8 第 8 条):从最新一段沿 `continuation` 往前读,默认只读到模型视图与留下的请求戳
// 用得到的那一段为止——长期会话的记录随保留期变长,重启不必每次把 30 天的段全读一遍。

/// 读好的主链段(从旧到新),拼账与清理共用这一次解析。
public struct MainLedgerSegments: Sendable {
    /// 最新一段的全部行
    let newestLines: [JournalLine]
    /// 读了的段(从旧到新)
    let segments: [SessionJournal.ParsedSession]
    /// 没读的更早那一段(最旧那段的 continuation;nil = 已读到链头)
    let olderHead: String?
}

extension SessionJournal {
    /// 读主链:最新一段有账的 Agent 记录,沿 continuation 往前。`neededOnly` 时读到「要用的下界」所在的段为止:
    /// 下界 = 最近一次压缩成功时记下的视图下界(`CompactionEnd.viewFloorSeq`),再并上要用的段里请求戳引用的序号,
    /// 重复到不变(与清理保留的段一致)。没有压缩成功过(或记录里没有下界)就读到链头。
    public func loadMainLedger(maxFiles: Int = 100_000, neededOnly: Bool = true) -> MainLedgerSegments? {
        guard let (lines, newest) = newestAgentSegment() else { return nil }
        var chain = [newest]  // 从新到旧
        var visited = Set<String>()
        while true {
            let oldest = chain[chain.count - 1]
            if neededOnly, let floor = Self.neededFloor(newestFirst: chain), let first = oldest.ledger.first?.seq, first <= floor {
                return MainLedgerSegments(newestLines: lines, segments: chain.reversed(),
                                          olderHead: oldest.restartsLedger ? nil : oldest.continues)
            }
            guard !oldest.restartsLedger, let from = oldest.continues, chain.count < maxFiles, visited.insert(from).inserted,
                  let earlier = (try? Self.readLines(fileURL(for: from))).flatMap({ Self.parse($0, id: from) }) else {
                return MainLedgerSegments(newestLines: lines, segments: chain.reversed(), olderHead: nil)
            }
            chain.append(earlier)
        }
    }

    /// 最新一段有账的 Agent 记录(或「重新开始」写的新账第一段)与它的全部行。
    func newestAgentSegment() -> (lines: [JournalLine], parsed: ParsedSession)? {
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }
            .map { String($0.dropLast(".jsonl".count)) }
            .sorted(by: >)
        var index = 0
        while index < ids.count {
            // 同一秒里开的几场,文件名只差随机后缀、排不出先后:一起读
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
            if let newest = candidates.filter({ !superseded.contains($0.parsed.id) }).max(by: {
                ($0.parsed.ledger.last?.seq ?? 0, $0.parsed.id) < ($1.parsed.ledger.last?.seq ?? 0, $1.parsed.id)
            }) {
                return newest
            }
        }
        return nil
    }

    /// 已读的段(从新到旧)要用的下界:最近一次压缩成功记下的视图下界,并上「最后一条不低于下界的段」里请求戳引用的序号,
    /// 重复到不变。没有可用的下界返回 nil(要读到链头)。
    static func neededFloor(newestFirst chain: [ParsedSession]) -> Int? {
        var viewFloor: Int??
        search: for segment in chain {
            for entry in segment.ledger.reversed() {
                if case .compactionEnd(let end) = entry.kind, end.failure == nil {
                    viewFloor = .some(end.viewFloorSeq)
                    break search
                }
            }
        }
        guard case .some(.some(var floor)) = viewFloor else { return nil }
        while true {
            let referenced = chain.filter { ($0.ledger.last?.seq ?? .min) >= floor }
                .flatMap { $0.ledger.compactMap(\.requestStamp).flatMap { [$0.requestSeq] + $0.sentSeqs } }
            guard let lowest = referenced.min(), lowest < floor else { return floor }
            floor = lowest
        }
    }

    /// 没读的更早的段(从新到旧):只看每段开头几行找 continuation(接续行写在条目之前),不解析整份记录。
    func olderSegmentIDs(from head: String?, maxFiles: Int = 100_000) -> [String] {
        var ids: [String] = []
        var visited = Set<String>()
        var next = head
        while let id = next, ids.count < maxFiles, visited.insert(id).inserted,
              let text = try? String(contentsOf: fileURL(for: id), encoding: .utf8) {
            ids.append(id)
            next = nil
            let decoder = JSONDecoder()
            for line in text.split(separator: "\n").prefix(8) {
                guard let parsed = try? decoder.decode(JournalLine.self, from: Data(line.utf8)) else { continue }
                if case .continuation(let c) = parsed.entry { next = c.from; break }
                if case .ledgerRestart = parsed.entry { break }
                if case .item = parsed.entry { break }
                if case .ledgerRecord = parsed.entry { break }
            }
        }
        return ids
    }
}
