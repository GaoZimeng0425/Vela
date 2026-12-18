import Foundation
import AgentCore
import Transcriber

/// 会话记录(ADR-0020):`<directory>/<id>.jsonl` 一场一个文件(主 Agent 是一本长期会话分段记,一段一个文件,ADR-0024 4.8 第 8 条)、只追加;观察截图存 `<directory>/<id>/obs-<seq>.jpg`。
/// 写入尽力而为——失败只打调试日志,不影响会话。
public struct SessionJournal: Sendable {
    public let directory: URL
    let now: @Sendable () -> Date
    /// 本进程发过号的记录 id(拷贝共用一份):清理前对账据此分辨「本进程开的运行」,不比墙钟(时钟回调也不错判)
    private let issued = IssuedIDs()

    public init(directory: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    /// 这份记录是不是本进程(这个 `SessionJournal` 及其拷贝)开的
    public func isOpenedHere(_ id: String) -> Bool {
        issued.contains(id)
    }

    public func fileURL(for id: String) -> URL {
        directory.appendingPathComponent("\(id).jsonl")
    }

    /// 开一场:发号并写 `session-start`。
    public func open(_ start: JournalEntry.SessionStart) async -> SessionTape {
        let tape = makeTape()
        await tape.record(.sessionStart(start))
        return tape
    }

    /// 当场发号、还没写任何行的写入端(调用方接着记开场行)。文件名按发号时刻排序:
    /// 主 Agent 在收下输入的那一刻就发号,文件序与输入先后一致
    func makeTape() -> SessionTape {
        let id = Self.makeID(now())
        issued.insert(id)
        return SessionTape(id: id, journal: self, now: now)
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

    /// 不进 Time Machine 备份:保留期(录音 7 天;记录 30 天,主 Agent 链上仍要用的段留得更久,见 `prune`)管不到备份里的副本。
    public func excludeFromBackup() {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? Self.makePrivateDirectory(directory)
        try? url.setResourceValues(values)
    }

    // MARK: - 清理

    /// 会话记录的保留期(天,ADR-0020 第 4 条)。记忆启动补档案也按它:更早结束的任务不再补(用户手删的旧档案不会被补回)
    public static let retentionDays = 30

    /// 记录与本场附件目录保留 `keepingDays` 天;其中的原始录音只留 `audioKeepingDays` 天(人声更敏感、体积大)。
    /// 主 Agent 链上的段另有条件(`protectedAgentSegments`):段里还有在模型视图里的条目、或更旧的段还没删,就留着。
    /// 附件目录的年龄看同名记录文件——删录音会刷新目录的修改时间,不能让它推迟整场的清理。
    /// `mainLedger`:启动时拼账已读好的主链段(拼账与清理共用一次解析);nil = 这里现读。
    /// `ensureArchived`:动手删之前先对一遍记忆(ADR-0024 4.9 第 9 条「先补后删」)——经 `ArchiveCollector` 交出还在盘上、
    /// 调用方还要的干活 Agent 会话记录与要删的主 Agent 旧段里的每个检查点(`ArchiveSources`),由调用方把记忆里缺的补上,
    /// 返回没能补进的那些会话记录 id:这些文件(连同附件目录)这次不删,下次清理再对。要删却读不出原料的(`unreadable`)同样留着,
    /// 超过两倍保留期才放弃(记警告后照删)。nil = 不对账(没接记忆)。
    /// 主链上的段补不进时只留那一段:比它更旧、已补进的段照删,它就成了接不上前一段的孤段——这是有意的:读链读到它为止
    /// (前一段读不出即到链头),下次清理补进后照常删;不为一段补不进把更早的段全扣住。
    public func prune(keepingDays days: Int = SessionJournal.retentionDays, audioKeepingDays audioDays: Int = 7,
                      mainLedger: MainLedgerSegments? = nil,
                      ensureArchived: (@Sendable (ArchiveCollector) -> Set<String>)? = nil) {
        let fm = FileManager.default
        let cutoff = now().addingTimeInterval(-Double(days) * 86_400)
        let audioCutoff = now().addingTimeInterval(-Double(audioDays) * 86_400)
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        // 主 Agent 链上还要留的段(连同附件目录)不按 30 天删:要等段里的条目都不在模型视图里、且从最旧删起
        // 归档的旧账最新一段还在保留期内的,同样保护(切回旧对话要整本拼得回,ADR-0032)
        let protected = protectedAgentSegments(cutoff: cutoff, load: mainLedger ?? loadMainLedger())
            .union(protectedArchivedSegments(cutoff: cutoff))
        func modified(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        // 先补后删:这次要删的记录文件先交给记忆对一遍,补不进的留着
        let deleting = Set(names.filter { $0.hasSuffix(".jsonl") }.map { String($0.dropLast(".jsonl".count)) }
            .filter { !protected.contains($0) && (modified(fileURL(for: $0)).map { $0 < cutoff } ?? false) })
        var unreadable = Set<String>()
        let unarchived = ensureArchived.map { ensure in
            ensure { needsTask in
                let sources = archiveSources(names: names, deleting: deleting, needsTask: needsTask)
                unreadable = sources.unreadable
                return sources
            }
        } ?? []
        // 读不出原料的留着等下次;超过两倍保留期还读不出,放弃(记一笔)
        let giveUp = now().addingTimeInterval(-Double(days) * 2 * 86_400)
        let held = unreadable.filter { id in
            guard let date = modified(fileURL(for: id)), date < giveUp else { return true }
            DebugLog.write("会话记录 \(id) 读不出、没法对账,已超过 \(days * 2) 天,放弃对账照删")
            return false
        }
        let kept = protected.union(unarchived).union(held)
        // 旧记录转换器的归档目录与暂存目录不按龄清理:归档是「改名挪走、不删」的后悔药,
        // 暂存是在途提交的工作区;两个名字都取自转换器那一处(ADR-0033 第 6 节),这里不写第二份字面量
        let upgradeKeeper: Set<String> = [SessionUpgrade.defaultArchiveDirName, UpgradePaths.stagingDirectoryName]
        func remove(_ url: URL) {
            do {
                try fm.removeItem(at: url)
            } catch {
                DebugLog.write("会话记录清理失败 \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        // 先处理附件目录(年龄要看同名记录文件,记录文件得还在),再处理记录文件
        for name in names.sorted(by: { !$0.hasSuffix(".jsonl") && $1.hasSuffix(".jsonl") }) {
            let url = directory.appendingPathComponent(name)
            if name.hasSuffix(".jsonl") {
                if deleting.contains(String(name.dropLast(".jsonl".count))), !kept.contains(String(name.dropLast(".jsonl".count))) {
                    remove(url)
                }
                continue
            }
            // 只进真目录(不跟随符号链接到别处删文件);转换器的归档与暂存目录跳过
            guard (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory else { continue }
            guard !upgradeKeeper.contains(name) else { continue }
            let owner = fileURL(for: name)
            guard let age = modified(owner) ?? modified(url) else { continue }
            if age < cutoff, !kept.contains(name) {
                remove(url)
                continue
            }
            for file in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] where file.hasPrefix("utterance-") && file.hasSuffix(".wav") {
                let audio = url.appendingPathComponent(file)
                if let date = modified(audio), date < audioCutoff { remove(audio) }
            }
        }
    }

    /// 写盘失败:不看调试开关,一律写 stderr(长期会话的账靠这些行重建,丢行要能被看见)。
    static func reportWriteFailure(_ message: String) {
        FileHandle.standardError.write(Data("[vela-journal] \(message)\n".utf8))
    }

    // MARK: - 读回

    /// 读一场的全部行;坏行跳过。
    /// 容错解码:非法 UTF-8(如进程退出时尾部只写了半个字符)换成替换字符,只坏那一行,不让整份读不出。
    public static func readLines(_ url: URL) throws -> [JournalLine] {
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(JournalLine.self, from: Data($0.utf8)) }
    }
}

/// 本进程发过号的记录 id(加锁的集合)
final class IssuedIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var ids = Set<String>()

    func insert(_ id: String) { lock.withLock { _ = ids.insert(id) } }
    func contains(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
}

/// 一场会话的写入端:按序编号、逐行追加;观察截图另存。
public actor SessionTape {
    public nonisolated let id: String
    private let journal: SessionJournal
    private let now: @Sendable () -> Date
    private let encoder: JSONEncoder
    private var seq = 0
    private var directoryReady = false
    /// 写盘失败了几行(调用方需要确认某行确实落盘时看它)
    public private(set) var failedWrites = 0

    init(id: String, journal: SessionJournal, now: @escaping @Sendable () -> Date) {
        self.id = id
        self.journal = journal
        self.now = now
        encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
    }

    /// `timing`:这一行在写入队列里的时刻(调用方在主线程上记);排队不慢(见 `WriteTiming.slowAfter`)的不带
    public func record(_ entry: JournalEntry, audio: RecordedAudio? = nil, timing: WriteTiming? = nil) {
        let current = seq
        seq += 1
        var entry = entry
        if case .item(let record) = entry { entry = .item(detachImage(record, seq: current)) }
        if case .utterance(var said) = entry, let audio, !audio.samples.isEmpty {
            said.audio = saveFile(Self.wav(audio), name: "utterance-\(current).wav")
            entry = .utterance(said)
        }
        do {
            let writtenAt = now()
            var data = try encoder.encode(JournalLine(sessionId: id, seq: current, timestamp: writtenAt, entry: entry,
                                                       timing: timing.flatMap { $0.isSlow(writtenAt: writtenAt) ? $0 : nil }))
            data.append(0x0A)
            try append(data)
        } catch {
            failedWrites += 1
            SessionJournal.reportWriteFailure("会话记录 \(id) 写入失败(这一行丢了,重启重建会少它): \(error.localizedDescription)")
        }
    }

    /// 截图字节另存为文件,条目里只留文件名(观察 = obs-<seq>.jpg,工具结果 = tool-<seq>.jpg)。
    private func detachImage(_ record: ItemRecord, seq: Int) -> ItemRecord {
        switch record.item {
        case .observation(let obs) where obs.imageJPEG != nil:
            var copy = record
            copy.item = .observation(Observation(text: obs.text, capturedAt: obs.capturedAt))
            copy.image = saveImage(obs.imageJPEG!, name: "obs-\(seq).jpg")
            return copy
        case .toolResult(let callID, let name, let result) where result.image != nil:
            // 票 A-2:重建时带上 effect,快照分档不丢(截图字节照旧剥离到文件)
            var copy = record
            copy.item = .toolResult(callID: callID, name: name, result: ToolResult(ok: result.ok, detail: result.detail, effect: result.effect))
            copy.image = saveImage(result.image!, name: "tool-\(seq).jpg")
            return copy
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
        // 不 fsync:写完交给系统缓存即算落盘。挡得住进程崩溃、被杀,挡不住断电或内核崩溃(那一级丢最后几行)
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
            SessionJournal.reportWriteFailure("会话附件 \(id)/\(name) 写入失败: \(error.localizedDescription)")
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
