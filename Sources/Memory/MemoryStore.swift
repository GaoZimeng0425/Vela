import Foundation

/// 写记忆失败(重试一次仍失败):调用方记警告,不挡运行;兜底是清理前的对账(ADR-0024 4.9 第 9 条)
public struct MemoryWriteFailed: Error, Equatable, CustomStringConvertible {
    public let path: String
    public let reason: String
    public var description: String { "记忆写不进 \(path):\(reason)" }
}

/// 写入的结果:新写了一条,或早就有了(任务档案按任务号、检查点按出处查重)
public enum MemoryWriteOutcome: Sendable, Equatable {
    case written(id: String)
    case alreadyArchived(id: String)

    public var id: String {
        switch self {
        case .written(let id), .alreadyArchived(let id): id
        }
    }
}

/// 主 Agent 的记忆(ADR-0024 4.9):`<directory>/` 下的纯文本——任务档案按月追加(`tasks/2026-12.md`),
/// 检查点与笔记一条一个文件(`checkpoints/<编号>.md`、`notes/<编号>.md`)。不过期,要清由用户删;
/// 目录 0700、文件 0600(同会话记录),不标「不进备份」——记忆是要长期留的。
///
/// 写之前一律抹密钥(`SecretRedactor`)。读每次现扫目录,按文件的修改时间与大小缓存解析结果——用户手改了文件,下次读就是新的。
/// 线程安全:读写都在一把锁里(只在同步函数里加锁)。
public final class MemoryStore: @unchecked Sendable {
    public let directory: URL
    private let makeSuffix: @Sendable () -> String
    private let lock = NSLock()
    private var cache: [String: CachedFile] = [:]

    private struct CachedFile {
        let modified: Date?
        let size: Int?
        let entries: [MemoryEntry]
    }

    public init(directory: URL, makeSuffix: @escaping @Sendable () -> String = MemoryStore.randomSuffix) {
        self.directory = directory
        self.makeSuffix = makeSuffix
    }

    /// 6 位小写十六进制
    public static func randomSuffix() -> String {
        String(format: "%06x", UInt32.random(in: 0...0xFFFFFF))
    }

    /// 检查点、笔记的编号写法:`c-` / `n-` + 6 位小写十六进制。外来的编号先核对,拼不出别的路径
    public static func isWellFormedFileID(_ id: String) -> Bool {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "c" || parts[0] == "n", parts[1].count == 6 else { return false }
        return parts[1].allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    var tasksDirectory: URL { directory.appendingPathComponent("tasks") }
    var checkpointsDirectory: URL { directory.appendingPathComponent("checkpoints") }
    var notesDirectory: URL { directory.appendingPathComponent("notes") }

    // MARK: - 写

    /// 写一条任务档案(按月追加);同一任务号已有档案就不再写
    @discardableResult
    public func archiveTask(_ archive: TaskArchive) throws -> MemoryWriteOutcome {
        try locked {
            guard !loadEntries().contains(where: { $0.kind == .taskArchive && $0.id == archive.taskID }) else {
                return .alreadyArchived(id: archive.taskID)
            }
            let date = archive.endedAt ?? archive.dispatchedAt ?? archive.startedAt ?? Date()
            let url = tasksDirectory.appendingPathComponent(MemoryMarkdown.month(date) + ".md")
            try append(SecretRedactor.redact(MemoryMarkdown.render(archive)), to: url)
            return .written(id: archive.taskID)
        }
    }

    /// 存一份检查点;同一出处(会话记录段 + 账序号)已有存档就不再写
    @discardableResult
    public func saveCheckpoint(_ checkpoint: CheckpointArchive) throws -> MemoryWriteOutcome {
        try locked {
            if let existing = checkpointID(journalID: checkpoint.journalID, ledgerSeq: checkpoint.ledgerSeq) {
                return .alreadyArchived(id: existing)
            }
            let id = try freshID(prefix: "c", in: checkpointsDirectory)
            let text = SecretRedactor.redact(MemoryMarkdown.render(checkpoint, id: id))
            try create(text, at: checkpointsDirectory.appendingPathComponent(id + ".md"))
            return .written(id: id)
        }
    }

    /// 记一条笔记,返回编号
    @discardableResult
    public func saveNote(_ note: MemoryNote) throws -> String {
        try locked {
            let id = try freshID(prefix: "n", in: notesDirectory)
            try create(SecretRedactor.redact(MemoryMarkdown.render(note, id: id)), at: notesDirectory.appendingPathComponent(id + ".md"))
            return id
        }
    }

    /// 删一条笔记(「别记这个了」);没有这条返回 false。只删笔记:编号不是笔记的写法直接返回 false
    @discardableResult
    public func deleteNote(id: String) throws -> Bool {
        try locked {
            guard Self.isWellFormedFileID(id), id.hasPrefix("n-") else { return false }
            let url = notesDirectory.appendingPathComponent(id + ".md")
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                throw MemoryWriteFailed(path: url.path, reason: error.localizedDescription)
            }
            cache[url.path] = nil
            return true
        }
    }

    // MARK: - 读

    /// 全部记忆,按时刻从旧到新(同一编号只留第一条)
    public func entries() -> [MemoryEntry] {
        locked { loadEntries() }
    }

    /// 按编号取一条
    public func entry(id: String) -> MemoryEntry? {
        entries().first { $0.id == id }
    }

    /// 按任务号取档案
    public func taskArchive(taskID: String) -> TaskArchive? {
        guard let entry = entries().first(where: { $0.kind == .taskArchive && $0.id == taskID }) else { return nil }
        return MemoryMarkdown.parseTask(Substring(entry.body))
    }

    /// 这个出处的检查点有没有存档
    public func hasCheckpoint(journalID: String?, ledgerSeq: Int) -> Bool {
        locked { checkpointID(journalID: journalID, ledgerSeq: ledgerSeq) != nil }
    }

    // MARK: - 内部

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func checkpointID(journalID: String?, ledgerSeq: Int) -> String? {
        loadEntries().first { entry in
            guard entry.kind == .checkpointArchive,
                  let origin = MemoryMarkdown.split(file: entry.body).fields["出处"].flatMap(MemoryMarkdown.checkpointOrigin) else {
                return false
            }
            return origin.journalID == journalID && origin.seq == ledgerSeq
        }?.id
    }

    /// 发一个目录里还没有的编号(撞了就换,最多试 16 次)
    private func freshID(prefix: String, in folder: URL) throws -> String {
        for _ in 0..<16 {
            let id = "\(prefix)-\(makeSuffix())"
            if Self.isWellFormedFileID(id), !FileManager.default.fileExists(atPath: folder.appendingPathComponent(id + ".md").path) {
                return id
            }
        }
        throw MemoryWriteFailed(path: folder.path, reason: "发不出不重复的编号")
    }

    private func loadEntries() -> [MemoryEntry] {
        var all: [MemoryEntry] = []
        var seen = Set<String>()
        for (folder, kind) in [(tasksDirectory, MemoryKind.taskArchive), (checkpointsDirectory, .checkpointArchive),
                               (notesDirectory, .note)] {
            for url in markdownFiles(in: folder) {
                for entry in entries(of: url, kind: kind) where seen.insert(entry.id).inserted { all.append(entry) }
            }
        }
        return all.enumerated().sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }.map(\.element)
    }

    private func markdownFiles(in folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".md") }.sorted().map { folder.appendingPathComponent($0) }
    }

    /// 一个文件里的记忆(按修改时间与大小缓存)
    private func entries(of url: URL, kind: MemoryKind) -> [MemoryEntry] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = attributes?[.modificationDate] as? Date
        let size = (attributes?[.size] as? NSNumber)?.intValue
        if let cached = cache[url.path], cached.modified == modified, cached.size == size { return cached.entries }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let parsed = kind == .taskArchive ? Self.taskEntries(text) : Self.fileEntry(text, url: url, kind: kind).map { [$0] } ?? []
        cache[url.path] = CachedFile(modified: modified, size: size, entries: parsed)
        return parsed
    }

    static func taskEntries(_ text: String) -> [MemoryEntry] {
        MemoryMarkdown.taskSections(text).compactMap { section in
            guard let archive = MemoryMarkdown.parseTask(section),
                  let date = archive.endedAt ?? archive.dispatchedAt ?? archive.startedAt else { return nil }
            let body = section.trimmingCharacters(in: .whitespacesAndNewlines)
            return MemoryEntry(id: archive.taskID, kind: .taskArchive, date: date,
                               line: MemoryMarkdown.headSentence(archive.instruction), body: body)
        }
    }

    static func fileEntry(_ text: String, url: URL, kind: MemoryKind) -> MemoryEntry? {
        let id = url.deletingPathExtension().lastPathComponent
        guard isWellFormedFileID(id) else { return nil }
        let (fields, body) = MemoryMarkdown.split(file: text)
        guard let date = fields["时间"].flatMap(MemoryMarkdown.parseTimestamp) else { return nil }
        let line = kind == .checkpointArchive
            ? MemoryMarkdown.day(date) + " " + (MemoryMarkdown.currentWork(in: body) ?? MemoryMarkdown.headSentence(body))
            : MemoryMarkdown.headSentence(body)
        return MemoryEntry(id: id, kind: kind, date: date, line: line, body: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - 落盘(失败重试一次)

    private func prepare(_ folder: URL) throws {
        let fm = FileManager.default
        for url in [directory, folder] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    private func retrying(_ url: URL, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch {
            do {
                try body()
            } catch {
                throw MemoryWriteFailed(path: url.path, reason: error.localizedDescription)
            }
        }
    }

    private func create(_ text: String, at url: URL) throws {
        try retrying(url) {
            try prepare(url.deletingLastPathComponent())
            guard FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8),
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    /// 追加一节:文件已有内容时先空一行
    private func append(_ text: String, to url: URL) throws {
        try retrying(url) {
            try prepare(url.deletingLastPathComponent())
            let fm = FileManager.default
            guard fm.fileExists(atPath: url.path) else {
                guard fm.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            try handle.write(contentsOf: Data(((end > 0 ? "\n" : "") + text).utf8))
        }
    }
}
