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
    /// 比最新一段还新、账上什么都没有的主 Agent 记录里的旁注:那次运行收下了输入(开场旁注已落盘),
    /// 还没来得及写开场条目就退出了——这些输入也算没读
    var orphanNotes: [JournalEntry.InboxNote] = []
}

extension SessionJournal {
    /// 读主链:最新一段有账的 Agent 记录,沿 continuation 往前。`neededOnly` 时读到保留下界所在的段为止
    /// (`retentionFloor`:最近一次压缩成功时记下的视图下界,并上它之后的回复引用到的最小序号;单次计算,与清理保留的段一致);
    /// 那段若是同一次运行里压缩换出来的,再往前读到这次运行的第一段。没有压缩成功过(或记录里没有下界)就读到链头。
    public func loadMainLedger(maxFiles: Int = 100_000, neededOnly: Bool = true) -> MainLedgerSegments? {
        guard let (lines, newest, orphanNotes) = newestAgentSegment() else { return nil }
        return loadChain(lines: lines, newest: newest, orphanNotes: orphanNotes, maxFiles: maxFiles, neededOnly: neededOnly)
    }

    /// 读一本账(当前这本或归档的旧账):从 `head`(这本最新一段)沿 continuation 往前,读法同 `loadMainLedger`。
    /// 段不在、读不出或不是主 Agent 的记录为 nil;外来的 id(写法不对)不读盘
    public func loadLedger(head: String, maxFiles: Int = 100_000, neededOnly: Bool = true) -> MainLedgerSegments? {
        guard Self.isWellFormedID(head), let lines = try? Self.readLines(fileURL(for: head)),
              let parsed = Self.parse(lines, id: head), parsed.kind == .agent else { return nil }
        return loadChain(lines: lines, newest: parsed, orphanNotes: [], maxFiles: maxFiles, neededOnly: neededOnly)
    }

    private func loadChain(lines: [JournalLine], newest: ParsedSession, orphanNotes: [JournalEntry.InboxNote],
                           maxFiles: Int, neededOnly: Bool) -> MainLedgerSegments {
        var chain = [newest]  // 从新到旧
        var visited = Set<String>()
        while true {
            let oldest = chain[chain.count - 1]
            // 读到保留下界所在的段为止;那段若是同一次运行里压缩换出来的,接着读到这次运行的第一段(「未处理」要看全)
            if neededOnly, !oldest.continuesSameRun, let floor = Self.neededFloor(newestFirst: chain),
               let first = oldest.ledger.first?.seq, first <= floor {
                return MainLedgerSegments(newestLines: lines, segments: chain.reversed(),
                                          olderHead: oldest.restartsLedger ? nil : oldest.continues, orphanNotes: orphanNotes)
            }
            guard !oldest.restartsLedger, let from = oldest.continues, chain.count < maxFiles, visited.insert(from).inserted,
                  let earlier = (try? Self.readLines(fileURL(for: from))).flatMap({ Self.parse($0, id: from) }) else {
                return MainLedgerSegments(newestLines: lines, segments: chain.reversed(), olderHead: nil,
                                          orphanNotes: orphanNotes)
            }
            chain.append(earlier)
        }
    }

    /// 最新一段有账的 Agent 记录(或「重新开始」写的新账第一段、切回旧对话写的第一段)与它的全部行;
    /// 连同比它新、没有账却有旁注的 Agent 记录里的旁注(从旧到新)。
    func newestAgentSegment() -> (lines: [JournalLine], parsed: ParsedSession, orphanNotes: [JournalEntry.InboxNote])? {
        var orphans: [JournalEntry.InboxNote] = []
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
            let parsedGroup = group.compactMap { id -> (lines: [JournalLine], parsed: ParsedSession)? in
                guard let lines = try? Self.readLines(fileURL(for: id)), let parsed = Self.parse(lines, id: id),
                      parsed.kind == .agent else { return nil }
                return (lines, parsed)
            }
            // 没有账、有旁注:收下输入后还没写开场条目就退出的那次运行
            orphans = parsedGroup.filter { !$0.parsed.hasLedger && !$0.parsed.startsBook }
                .sorted { $0.parsed.id < $1.parsed.id }.flatMap(\.parsed.unread) + orphans
            let candidates = parsedGroup.filter { $0.parsed.hasLedger || $0.parsed.startsBook }
            // 被同组别的文件接上(continuation、切回)或归档(重新开始、切回)的那个更旧,先排除;剩下的取账序号最大的
            let superseded = Set(candidates.flatMap { [$0.parsed.continues, $0.parsed.archived].compactMap { $0 } })
            if let newest = candidates.filter({ !superseded.contains($0.parsed.id) }).max(by: {
                ($0.parsed.ledger.last?.seq ?? 0, $0.parsed.id) < ($1.parsed.ledger.last?.seq ?? 0, $1.parsed.id)
            }) {
                return (newest.lines, newest.parsed, orphans)
            }
        }
        return nil
    }

    /// 已读的段(从新到旧)要用的下界:最近一次压缩成功记下的视图下界 F 所在的段读到之后,取保留下界
    /// (`retentionFloor`);还没读到 F 所在的段、或没有可用的 F,返回 nil(接着读;没有 F 就读到链头)。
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
        guard case .some(.some(let floor)) = viewFloor,
              let first = chain.last?.ledger.first?.seq, first <= floor else { return nil }
        return retentionFloor(viewFloor: floor, entries: chain.flatMap(\.ledger))
    }

    /// 保留下界(单次计算,不迭代):视图下界,与「序号不小于视图下界的模型回复」的请求戳引用到的最小序号(请求配置、
    /// 发出的条目),取小。保证的范围是「视图下界之后的回复能逐字复原」;更早的回复只剩检查点——
    /// 若把更早回复的引用也算进来、再迭代,引用会一段接一段传到链头,什么都删不掉。
    static func retentionFloor(viewFloor: Int, entries: [LedgerEntry]) -> Int {
        let referenced = entries.lazy.filter { $0.seq >= viewFloor }.compactMap(\.requestStamp)
            .flatMap { [$0.requestSeq] + $0.sentSeqs }
        return min(viewFloor, referenced.min() ?? viewFloor)
    }

    /// 没读的更早的段(从新到旧):只看每段开头几行找 continuation(接续行写在条目之前),不解析整份记录。
    func olderSegmentIDs(from head: String?, maxFiles: Int = 100_000) -> [String] {
        var ids: [String] = []
        var visited = Set<String>()
        var next = head
        while let id = next, ids.count < maxFiles, visited.insert(id).inserted, let text = Self.head(of: fileURL(for: id)) {
            ids.append(id)
            next = nil
            let decoder = JSONDecoder()
            for line in text.split(separator: "\n").prefix(8) {
                guard let parsed = try? decoder.decode(JournalLine.self, from: Data(line.utf8)) else { continue }
                if case .continuation(let c) = parsed.entry { next = c.from; break }
                if case .ledgerResume(let r) = parsed.entry { next = r.resumed; break }
                if case .ledgerRestart = parsed.entry { break }
                if case .item = parsed.entry { break }
                if case .ledgerRecord = parsed.entry { break }
            }
        }
        return ids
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
