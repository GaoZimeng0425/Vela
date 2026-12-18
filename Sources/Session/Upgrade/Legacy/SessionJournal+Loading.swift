import Foundation
import AgentCore

// 读一本旧账(ADR-0024 4.8 第 8 条):从最新一段沿 `continuation` 往前,把这条链上的记录文件读全。

extension SessionJournal {
    /// 读一本账(当前这本或归档的旧账):从 `head`(这本最新一段)沿 continuation 往前,读到链头(重新开始的第一段、
    /// 没有接续行、接的段读不出)或 `maxFiles` 段为止,从旧到新。段不在、读不出或不是主 Agent 的记录为 nil;
    /// 外来的 id(写法不对)不读盘
    func loadLedger(head: String, maxFiles: Int = 100_000) -> [ParsedSession]? {
        guard Self.isWellFormedID(head), let lines = try? Self.readLines(fileURL(for: head)),
              let newest = Self.parse(lines, id: head), newest.kind == .agent else { return nil }
        var chain = [newest]  // 从新到旧
        var visited: Set<String> = [head]
        while let oldest = chain.last, !oldest.restartsLedger, let from = oldest.continues, chain.count < maxFiles,
              visited.insert(from).inserted,
              let earlier = (try? Self.readLines(fileURL(for: from))).flatMap({ Self.parse($0, id: from) }) {
            chain.append(earlier)
        }
        return chain.reversed()
    }

    /// 最新一段有账的 Agent 记录(或「重新开始」写的新账第一段、切回旧对话写的第一段)。
    /// 比它新、只有旁注的记录不算(那次运行收下输入后还没写开场条目就退出了;旁注由转换器另行并进)
    func newestAgentSegment() -> ParsedSession? {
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
            let candidates = group.compactMap { id -> ParsedSession? in
                guard let lines = try? Self.readLines(fileURL(for: id)), let parsed = Self.parse(lines, id: id),
                      parsed.kind == .agent, parsed.hasLedger || parsed.startsBook else { return nil }
                return parsed
            }
            // 被同组别的文件接上(continuation、切回)或归档(重新开始、切回)的那个更旧,先排除;剩下的取账序号最大的
            let superseded = Set(candidates.flatMap { [$0.continues, $0.archived].compactMap { $0 } })
            if let newest = candidates.filter({ !superseded.contains($0.id) }).max(by: {
                ($0.ledger.last?.seq ?? 0, $0.id) < ($1.ledger.last?.seq ?? 0, $1.id)
            }) {
                return newest
            }
        }
        return nil
    }

    /// 只读文件开头这么多字节找接续行(开场、语音终稿、接续几行之内;终稿带分段时也够)
    static let headBytes = 64 * 1024

    /// 文件开头 `headBytes` 字节(按行截齐,最后半行丢掉);读不了为 nil。
    static func head(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: headBytes) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard data.count == headBytes, let lastBreak = text.lastIndex(of: "\n") else { return text }
        return String(text[..<lastBreak])
    }
}
