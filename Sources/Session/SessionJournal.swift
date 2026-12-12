import Foundation
import AgentCore
import Transcriber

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

    /// UTC 时间前缀 + 6 位随机十六进制:按文件名排序即时间序(夏令时回拨、改时区都不乱序)。
    static func makeID(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(formatter.string(from: date))-\(String(format: "%06x", UInt32.random(in: 0...0xFFFFFF)))"
    }

    /// 记录含原话、屏幕内容与截图:目录 0700(已存在的也收紧),本机其他账户不可读。
    static func makePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// 不进 Time Machine 备份:保留期(录音 7 天、记录 30 天)管不到备份里的副本。
    public func excludeFromBackup() {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? Self.makePrivateDirectory(directory)
        try? url.setResourceValues(values)
    }

    // MARK: - 清理

    /// 记录与本场附件目录保留 `keepingDays` 天;其中的原始录音只留 `audioKeepingDays` 天(人声更敏感、体积大)。
    /// 附件目录的年龄看同名记录文件——删录音会刷新目录的修改时间,不能让它推迟整场的清理。
    public func prune(keepingDays days: Int = 30, audioKeepingDays audioDays: Int = 7) {
        let fm = FileManager.default
        let cutoff = now().addingTimeInterval(-Double(days) * 86_400)
        let audioCutoff = now().addingTimeInterval(-Double(audioDays) * 86_400)
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        func modified(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        func remove(_ url: URL) {
            do {
                try fm.removeItem(at: url)
            } catch {
                AgentFlow.dbg("会话记录清理失败 \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        // 先处理附件目录(年龄要看同名记录文件,记录文件得还在),再处理记录文件
        for name in names.sorted(by: { !$0.hasSuffix(".jsonl") && $1.hasSuffix(".jsonl") }) {
            let url = directory.appendingPathComponent(name)
            if name.hasSuffix(".jsonl") {
                if let date = modified(url), date < cutoff { remove(url) }
                continue
            }
            // 只进真目录(不跟随符号链接到别处删文件)
            guard (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory else { continue }
            let owner = fileURL(for: name)
            guard let age = modified(owner) ?? modified(url) else { continue }
            if age < cutoff {
                remove(url)
                continue
            }
            for file in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] where file.hasPrefix("utterance-") && file.hasSuffix(".wav") {
                let audio = url.appendingPathComponent(file)
                if let date = modified(audio), date < audioCutoff { remove(audio) }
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
    /// 与运行期一致:一场里各轮(含出错、被拒、打断的那一轮)都把已入账的部分记作上次日志,所以不按收尾结局挑——
    /// 一场有几轮时 session-end 只记最重的那一轮,按它跳过会丢掉前面做完的轮次和没读的输入。
    /// 没有日志条目的(开麦失败、收音失败、没听到内容)照旧跳过。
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
                grantedRuleIDs: Set(session.end?.grantedRules ?? []),
                unreadInputs: session.unread)
        }
        return nil
    }

    private struct Parsed {
        var kind: SessionKind?
        var continues: String?
        var items: [ConversationItem] = []
        var end: (timestamp: Date, grantedRules: [String], outcome: JournalEntry.SessionEnd.Outcome)?
        /// 收件旁注(按进格先后;同一 id 只算第一条)与被读走的 id
        var notes: [JournalEntry.InboxNote] = []
        var readInputIDs: Set<String> = []

        /// 有旁注、没有条目:还没读(崩溃或被停止作废;ADR-0024 4.4 第 9 条)
        var unread: [JournalEntry.InboxNote] {
            var seen = Set<String>()
            return notes.filter { !readInputIDs.contains($0.id) && seen.insert($0.id).inserted }
        }
    }

    private static func parse(_ lines: [JournalLine]) -> Parsed? {
        guard !lines.isEmpty else { return nil }
        var parsed = Parsed()
        for line in lines {
            switch line.entry {
            case .sessionStart(let start): parsed.kind = start.kind
            case .continuation(let c): parsed.continues = c.from
            case .item(let record):
                parsed.items.append(record.item)
                if let id = record.inboxId { parsed.readInputIDs.insert(id) }
            case .inboxNote(let note): parsed.notes.append(note)
            case .sessionEnd(let end): parsed.end = (line.timestamp, end.grantedRules, end.outcome)
            default: break
            }
        }
        parsed.items += danglingResults(parsed.items)
        return parsed
    }

    /// 中途退出可能卡在工具调用与结果之间:给没有结果的调用补「已取消」(工单 13 同款配对),
    /// 否则带着它续接,模型接口会拒收孤立的工具调用。
    private static func danglingResults(_ items: [ConversationItem]) -> [ConversationItem] {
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

/// 重启恢复延续用的上一场(ADR-0014 经 ADR-0020 修订:从会话记录回读)。
public struct ContinuationSeed: Sendable, Equatable {
    public let sessionId: String
    public let conversation: Conversation
    public let endedAt: TimeInterval
    public let grantedRuleIDs: Set<String>
    /// 这一场里进了收件口却没被读走的输入(重启后标「未处理」,不自动跑;ADR-0024 4.4 第 9 条)
    public let unreadInputs: [JournalEntry.InboxNote]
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

    public func record(_ entry: JournalEntry, audio: RecordedAudio? = nil) {
        let current = seq
        seq += 1
        var entry = entry
        if case .item(let record) = entry { entry = .item(detachImage(record, seq: current)) }
        if case .utterance(var said) = entry, let audio, !audio.samples.isEmpty {
            said.audio = saveFile(Self.wav(audio), name: "utterance-\(current).wav")
            entry = .utterance(said)
        }
        do {
            var data = try encoder.encode(JournalLine(sessionId: id, seq: current, timestamp: now(), entry: entry))
            data.append(0x0A)
            try append(data)
        } catch {
            AgentFlow.dbg("会话记录写入失败: \(error.localizedDescription)")
        }
    }

    /// 截图字节另存为文件,条目里只留文件名(观察 = obs-<seq>.jpg,工具结果 = tool-<seq>.jpg)。
    private func detachImage(_ record: ItemRecord, seq: Int) -> ItemRecord {
        switch record.item {
        case .observation(let obs) where obs.imageJPEG != nil:
            return ItemRecord(item: .observation(Observation(text: obs.text, capturedAt: obs.capturedAt)),
                              image: saveImage(obs.imageJPEG!, name: "obs-\(seq).jpg"),
                              model: record.model, ms: record.ms, firstTextMs: record.firstTextMs)
        case .toolResult(let callID, let name, let result) where result.image != nil:
            // 票 A-2:重建时带上 effect,快照分档不丢(截图字节照旧剥离到文件)
            return ItemRecord(item: .toolResult(callID: callID, name: name, result: ToolResult(ok: result.ok, detail: result.detail, effect: result.effect)),
                              image: saveImage(result.image!, name: "tool-\(seq).jpg"),
                              model: record.model, ms: record.ms, firstTextMs: record.firstTextMs)
        default:
            return record
        }
    }

    private func append(_ data: Data) throws {
        let fm = FileManager.default
        let url = journal.fileURL(for: id)
        if !directoryReady {
            try SessionJournal.makePrivateDirectory(journal.directory)
            directoryReady = true
        }
        guard fm.fileExists(atPath: url.path) else {
            guard fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    /// 截图存 `<id>/<name>`;失败返回 nil(行照写,只是没有图)。
    private func saveImage(_ jpeg: Data, name: String) -> String? {
        saveFile(jpeg, name: name)
    }

    /// 存本场附件 `<id>/<name>`(0700 目录、0600 文件);失败返回 nil(行照写,只是没有附件)。
    private func saveFile(_ data: Data, name: String) -> String? {
        let dir = journal.directory.appendingPathComponent(id)
        do {
            try SessionJournal.makePrivateDirectory(journal.directory)
            try SessionJournal.makePrivateDirectory(dir)
            guard FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: data,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return name
        } catch {
            AgentFlow.dbg("会话附件写入失败 \(name): \(error.localizedDescription)")
            return nil
        }
    }

    /// 单声道 16-bit PCM WAV(录音存档;Float 截到 ±1)。
    static func wav(_ audio: RecordedAudio) -> Data {
        let rate = UInt32(audio.sampleRate.rounded())
        let dataBytes = UInt32(audio.samples.count * 2)
        var data = Data(capacity: 44 + Int(dataBytes))
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(rate); put(rate * 2); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(dataBytes)
        // 一次转换、一次追加(长录音也不逐采样追加);NaN 记为静音
        let pcm = audio.samples.map { $0.isNaN ? 0 : Int16((max(-1, min(1, $0)) * Float(Int16.max)).rounded()).littleEndian }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
