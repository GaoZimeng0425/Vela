import Foundation
import AgentCore

/// 会话记录(ADR-0020):`<directory>/<id>.jsonl` 一场一个文件、只追加;观察截图存 `<directory>/<id>/obs-<seq>.jpg`。
/// 写入尽力而为——失败只打调试日志,不影响会话。
public struct SessionJournal: Sendable {
    public let directory: URL
    private let now: @Sendable () -> Date

    public init(directory: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    public func fileURL(for id: String) -> URL {
        directory.appendingPathComponent("\(id).jsonl")
    }

    /// 开一场:发号并写 `session-start`。
    public func open(_ start: JournalEntry.SessionStart) async -> SessionTape {
        let tape = SessionTape(id: Self.makeID(now()), journal: self, now: now)
        await tape.record(.sessionStart(start))
        return tape
    }

    /// 本地时间前缀 + 6 位随机十六进制:按文件名排序即时间序。
    static func makeID(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(formatter.string(from: date))-\(String(format: "%06x", UInt32.random(in: 0...0xFFFFFF)))"
    }

    // MARK: - 清理

    /// 删除修改时间早于 `keepingDays` 天的记录与截图目录。
    public func prune(keepingDays days: Int = 30) {
        let fm = FileManager.default
        let cutoff = now().addingTimeInterval(-Double(days) * 86_400)
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  modified < cutoff else { continue }
            do {
                try fm.removeItem(at: url)
            } catch {
                AgentFlow.dbg("会话记录清理失败 \(name): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - 读回

    /// 读一场的全部行;坏行跳过。
    public static func readLines(_ url: URL) throws -> [JournalLine] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(JournalLine.self, from: Data($0.utf8)) }
    }

    /// 重启后的延续种子:最新一场有日志条目的 Agent 会话 + 沿 continuation 往前拼到 `budget` 条。
    public func lastAgentChain(budget: Int, maxDepth: Int = 50) -> ContinuationSeed? {
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }
            .map { String($0.dropLast(".jsonl".count)) }
            .sorted(by: >)
        for id in ids {
            guard let lines = try? Self.readLines(fileURL(for: id)), let session = Self.parse(lines),
                  session.kind == .agent, !session.items.isEmpty else { continue }
            var items = session.items
            var previous = session.continues
            var depth = 0
            while let from = previous, items.count < budget, depth < maxDepth,
                  let earlier = (try? Self.readLines(fileURL(for: from))).flatMap(Self.parse) {
                items = earlier.items + items
                previous = earlier.continues
                depth += 1
            }
            let ended = session.end?.timestamp ?? lines.last?.timestamp ?? now()
            return ContinuationSeed(
                sessionId: id,
                conversation: Conversation(items: items),
                endedAt: ended.timeIntervalSince1970,
                grantedRuleIDs: Set(session.end?.grantedRules ?? []))
        }
        return nil
    }

    private struct Parsed {
        var kind: SessionKind?
        var continues: String?
        var items: [ConversationItem] = []
        var end: (timestamp: Date, grantedRules: [String])?
    }

    private static func parse(_ lines: [JournalLine]) -> Parsed? {
        guard !lines.isEmpty else { return nil }
        var parsed = Parsed()
        for line in lines {
            switch line.entry {
            case .sessionStart(let start): parsed.kind = start.kind
            case .continuation(let c): parsed.continues = c.from
            case .item(let record): parsed.items.append(record.item)
            case .sessionEnd(let end): parsed.end = (line.timestamp, end.grantedRules)
            default: break
            }
        }
        return parsed
    }
}

/// 重启恢复延续用的上一场(ADR-0014 经 ADR-0020 修订:从会话记录回读)。
public struct ContinuationSeed: Sendable, Equatable {
    public let sessionId: String
    public let conversation: Conversation
    public let endedAt: TimeInterval
    public let grantedRuleIDs: Set<String>
}

/// 一场会话的写入端:按序编号、逐行追加;观察截图另存。
public actor SessionTape {
    public nonisolated let id: String
    private let journal: SessionJournal
    private let now: @Sendable () -> Date
    private let encoder: JSONEncoder
    private var seq = 0
    private var directoryReady = false

    init(id: String, journal: SessionJournal, now: @escaping @Sendable () -> Date) {
        self.id = id
        self.journal = journal
        self.now = now
        encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
    }

    public func record(_ entry: JournalEntry) {
        let current = seq
        seq += 1
        var entry = entry
        if case .item(var record) = entry, case .observation(let obs) = record.item, let jpeg = obs.imageJPEG {
            record.image = saveImage(jpeg, seq: current)
            record = ItemRecord(item: .observation(Observation(text: obs.text, capturedAt: obs.capturedAt)),
                                image: record.image, model: record.model, ms: record.ms, firstTextMs: record.firstTextMs)
            entry = .item(record)
        }
        do {
            var data = try encoder.encode(JournalLine(sessionId: id, seq: current, timestamp: now(), entry: entry))
            data.append(0x0A)
            try append(data)
        } catch {
            AgentFlow.dbg("会话记录写入失败: \(error.localizedDescription)")
        }
    }

    private func append(_ data: Data) throws {
        let fm = FileManager.default
        let url = journal.fileURL(for: id)
        if !directoryReady {
            try fm.createDirectory(at: journal.directory, withIntermediateDirectories: true)
            directoryReady = true
        }
        guard fm.fileExists(atPath: url.path) else {
            try data.write(to: url)
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    /// 截图存 `<id>/obs-<seq>.jpg`;失败返回 nil(行照写,只是没有图)。
    private func saveImage(_ jpeg: Data, seq: Int) -> String? {
        let name = "obs-\(seq).jpg"
        let dir = journal.directory.appendingPathComponent(id)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try jpeg.write(to: dir.appendingPathComponent(name))
            return name
        } catch {
            AgentFlow.dbg("会话截图写入失败: \(error.localizedDescription)")
            return nil
        }
    }
}
