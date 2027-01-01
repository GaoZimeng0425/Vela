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
/// 写之前逐字段抹密钥(`SecretRedactor`),再拼成 Markdown。读每次现扫目录,按文件的修改时间与大小缓存解析结果——用户手改了文件,下次读就是新的。
/// 线程安全:读写都在一把锁里(只在同步函数里加锁)。
public final class MemoryStore: @unchecked Sendable {
    public let directory: URL
    private let makeSuffix: @Sendable () -> String
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var cache: [String: CachedFile] = [:]
    /// 写过、还没刷到盘上的任务档案与检查点存档文件,及其所在目录(新建了目录的连同父目录),见 `flushToDisk`
    private var dirtyFiles = Set<String>()
    private var dirtyDirectories = Set<String>()

    private struct CachedFile {
        let modified: Date?
        let size: Int?
        let entries: [ParsedEntry]
    }

    /// 读回的一条,带「写全了没有」:同一编号出现几次(追加写到一半又重写)时取最后一条写全的
    struct ParsedEntry {
        let entry: MemoryEntry
        let isComplete: Bool
    }

    public init(directory: URL, makeSuffix: @escaping @Sendable () -> String = MemoryStore.randomSuffix,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory
        self.makeSuffix = makeSuffix
        self.now = now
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
    var daysDirectory: URL { directory.appendingPathComponent("days") }

    // MARK: - 写

    /// 写一条任务档案(按月追加);同一任务号已有档案就不再写。任务号写法不对的拒写(它会进节标题)
    @discardableResult
    public func archiveTask(_ archive: TaskArchive) throws -> MemoryWriteOutcome {
        guard TaskArchive.isWellFormedTaskID(archive.taskID) else {
            throw MemoryWriteFailed(path: tasksDirectory.path, reason: "任务号「\(MemoryMarkdown.flat(archive.taskID))」写法不对")
        }
        return try locked {
            // 一轮一节:这一轮(或更后的轮)已经写全了就不再写,旧节不动。只有写全的才算已有:
            // 写到一半的那节(崩溃、写失败没截干净)可以重写,读回取最后一条写全的
            let written = loadParsed().first { $0.entry.kind == .taskArchive && $0.entry.id == archive.taskID && $0.isComplete }
            if let round = written?.entry.taskArchive?.round, round >= archive.round {
                return .alreadyArchived(id: archive.taskID)
            }
            let archivedAt = now()
            let url = tasksDirectory.appendingPathComponent(MemoryMarkdown.month(archive.date ?? archivedAt) + ".md")
            try append(MemoryMarkdown.render(archive.redacted(), archivedAt: archivedAt), to: url)
            markDirty(url)
            return .written(id: archive.taskID)
        }
    }

    /// 存一份检查点;同一出处(会话记录段 + 账序号)已有存档就不再写。段为 nil 时按 (nil, 账序号) 认:没有会话记录时账序号
    /// 每次启动从头编,新检查点可能被误判为已有而不写(生产环境总有会话记录,只影响测试或异常配置)
    @discardableResult
    public func saveCheckpoint(_ checkpoint: CheckpointArchive) throws -> MemoryWriteOutcome {
        try locked {
            if let existing = checkpointID(journalID: checkpoint.journalID, ledgerSeq: checkpoint.ledgerSeq) {
                return .alreadyArchived(id: existing)
            }
            let id = try freshID(prefix: "c", in: checkpointsDirectory)
            let clean = CheckpointArchive(text: SecretRedactor.redact(checkpoint.text), journalID: checkpoint.journalID,
                                          ledgerSeq: checkpoint.ledgerSeq, recordedAt: checkpoint.recordedAt)
            let text = MemoryMarkdown.render(clean, id: id)
            let url = checkpointsDirectory.appendingPathComponent(id + ".md")
            try create(text, at: url)
            markDirty(url)
            return .written(id: id)
        }
    }

    /// 记一条笔记,返回编号。笔记已由长期记忆接手(ADR-0068),应用里不再写,旧的照样能搜;测试拿它造旧笔记
    @discardableResult
    public func saveNote(_ note: MemoryNote) throws -> String {
        try locked {
            let id = try freshID(prefix: "n", in: notesDirectory)
            let clean = MemoryNote(text: SecretRedactor.redact(note.text), context: note.context.map(SecretRedactor.redact),
                                   ledgerSeq: note.ledgerSeq, inputID: note.inputID, savedAt: note.savedAt)
            try create(MemoryMarkdown.render(clean, id: id), at: notesDirectory.appendingPathComponent(id + ".md"))
            return id
        }
    }

    /// 写当天那一篇(ADR-0068 第 12 条):整份一次换上,写到一半断掉不会留半篇让人当成做完了
    public func saveDay(_ article: DayArticle) throws {
        let url = url(ofDay: article.day)
        try locked {
            try retrying(url) {
                try prepare(daysDirectory)
                try Data(Self.dayText(article).utf8).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
    }

    // MARK: - 读

    /// 全部记忆,按时刻从旧到新(同一编号只留第一条)
    public func entries() -> [MemoryEntry] {
        locked { loadEntries() }
    }

    /// 每个记忆文件里的条目(全文检索索引用,ADR-0053:对账按文件记账,变了重建那一个文件)。
    /// 一个文件一条:任务档案按月一个文件、里面多条;检查点与笔记一条一个文件
    public func entriesByFile() -> [(url: URL, kind: MemoryKind, entries: [MemoryEntry])] {
        locked {
            var files: [(url: URL, kind: MemoryKind, entries: [MemoryEntry])] = []
            for (folder, kind) in [(tasksDirectory, MemoryKind.taskArchive), (checkpointsDirectory, MemoryKind.checkpointArchive),
                                   (notesDirectory, MemoryKind.note), (daysDirectory, MemoryKind.day), (wikiDirectory, MemoryKind.page)] {
                for url in markdownFiles(in: folder) {
                    files.append((url, kind, entries(of: url, kind: kind).map(\.entry)))
                }
            }
            return files
        }
    }

    /// 按编号取一条
    public func entry(id: String) -> MemoryEntry? {
        entries().first { $0.id == id }
    }

    /// 按任务号取档案
    public func taskArchive(taskID: String) -> TaskArchive? {
        entries().first { $0.kind == .taskArchive && $0.id == taskID }?.taskArchive
    }

    /// 这个出处的检查点有没有存档
    public func hasCheckpoint(journalID: String?, ledgerSeq: Int) -> Bool {
        locked { checkpointID(journalID: journalID, ledgerSeq: ledgerSeq) != nil }
    }

    /// 这个任务有没有写全的档案(写到一半的那节不算:它没有「原文」一行,对账要补全)
    public func hasCompleteTaskArchive(taskID: String) -> Bool {
        completeTaskIDs().contains(taskID)
    }

    /// 有写全档案的全部任务号(清理前对账开始时取一次,之后逐条集合查)
    public func completeTaskIDs() -> Set<String> {
        Set(completeTaskRounds().keys)
    }

    /// 写全的任务档案记到了第几轮
    public func completeTaskRounds() -> [String: Int] {
        locked {
            let written = loadParsed().filter { $0.entry.kind == .taskArchive && $0.isComplete }
            return Dictionary(written.map { ($0.entry.id, $0.entry.taskArchive?.round ?? 1) }, uniquingKeysWith: max)
        }
    }

    /// 检查点存档的出处:会话记录段 + 账序号
    public struct CheckpointOrigin: Hashable, Sendable {
        public let journalID: String?
        public let ledgerSeq: Int

        public init(journalID: String?, ledgerSeq: Int) {
            self.journalID = journalID
            self.ledgerSeq = ledgerSeq
        }
    }

    /// 已存档的全部检查点出处(清理前对账开始时取一次)
    public func checkpointOrigins() -> Set<CheckpointOrigin> {
        locked {
            Set(loadEntries().compactMap { entry in
                guard entry.kind == .checkpointArchive,
                      let origin = MemoryMarkdown.split(file: entry.body).fields["出处"].flatMap(MemoryMarkdown.checkpointOrigin) else {
                    return nil
                }
                return CheckpointOrigin(journalID: origin.journalID, ledgerSeq: origin.seq)
            })
        }
    }

    /// 把上次刷盘以来写过的任务档案、检查点存档刷到盘上:清理前对账写完、删会话记录之前调一次,免得断电后记录删了、
    /// 补的档案却没落盘。只碰写过的文件与它们所在的目录(新建了目录的连同父目录):逐个 fsync,最后一个改用 F_FULLFSYNC
    /// (让盘把缓存也写下去,整盘一次就够;不支持时退回 fsync)——落在最后一个打开成功的上。没写过什么就什么都不做。
    /// 打不开的放回待刷集合、下次再刷,交回它们(调用方记警告);已经不在了的(用户删了)没东西可刷,不放回
    @discardableResult
    public func flushToDisk() -> [String] {
        let (files, directories) = locked { () -> ([String], [String]) in
            defer {
                dirtyFiles.removeAll()
                dirtyDirectories.removeAll()
            }
            // 先文件、后目录;目录由深到浅
            return (dirtyFiles.sorted(), dirtyDirectories.sorted { $0.count > $1.count })
        }
        var failedFiles: [String] = []
        var failedDirectories: [String] = []
        // 打开成功的留到下一个打开成功时再 fsync,最后剩下的那个改用 F_FULLFSYNC
        var held: Int32?
        for (path, isFile) in files.map({ ($0, true) }) + directories.map({ ($0, false) }) {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else {
                if errno != ENOENT {
                    if isFile { failedFiles.append(path) } else { failedDirectories.append(path) }
                }
                continue
            }
            if let previous = held {
                _ = fsync(previous)
                close(previous)
            }
            held = fd
        }
        if let last = held {
            if fcntl(last, F_FULLFSYNC) != 0 { _ = fsync(last) }
            close(last)
        }
        if !failedFiles.isEmpty || !failedDirectories.isEmpty {
            locked {
                dirtyFiles.formUnion(failedFiles)
                dirtyDirectories.formUnion(failedDirectories)
            }
        }
        return failedFiles + failedDirectories
    }

    /// 待刷的文件与目录(测试看)
    var pendingFlush: (files: Set<String>, directories: Set<String>) {
        locked { (dirtyFiles, dirtyDirectories) }
    }

    /// 写过这个文件:它与所在目录待刷(锁里调)
    private func markDirty(_ url: URL) {
        dirtyFiles.insert(url.path)
        dirtyDirectories.insert(url.deletingLastPathComponent().path)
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
        loadParsed().map(\.entry)
    }

    /// 全部记忆:同一编号只留一条——最后一条写全的,都没写全就取最后一条
    private func loadParsed() -> [ParsedEntry] {
        var order: [String] = []
        var chosen: [String: ParsedEntry] = [:]
        for (folder, kind) in [(tasksDirectory, MemoryKind.taskArchive), (checkpointsDirectory, .checkpointArchive),
                               (notesDirectory, .note), (daysDirectory, .day), (wikiDirectory, .page)] {
            for url in markdownFiles(in: folder) {
                for parsed in entries(of: url, kind: kind) {
                    guard let existing = chosen[parsed.entry.id] else {
                        order.append(parsed.entry.id)
                        chosen[parsed.entry.id] = parsed
                        continue
                    }
                    if parsed.isComplete || !existing.isComplete { chosen[parsed.entry.id] = parsed }
                }
            }
        }
        let all = order.compactMap { chosen[$0] }
        return all.enumerated().sorted { ($0.element.entry.date, $0.offset) < ($1.element.entry.date, $1.offset) }.map(\.element)
    }

    private func markdownFiles(in folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".md") }.sorted().map { folder.appendingPathComponent($0) }
    }

    /// 一个文件里的记忆(按修改时间与大小缓存)
    private func entries(of url: URL, kind: MemoryKind) -> [ParsedEntry] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = attributes?[.modificationDate] as? Date
        let size = (attributes?[.size] as? NSNumber)?.intValue
        if let cached = cache[url.path], cached.modified == modified, cached.size == size { return cached.entries }
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let text = MemoryMarkdown.normalizingNewlines(raw)
        let parsed = kind == .taskArchive
            ? Self.taskEntries(text)
            : Self.fileEntry(text, url: url, kind: kind).map { [ParsedEntry(entry: $0, isComplete: true)] } ?? []
        cache[url.path] = CachedFile(modified: modified, size: size, entries: parsed)
        return parsed
    }

    static func taskEntries(_ text: String) -> [ParsedEntry] {
        MemoryMarkdown.taskSections(text).compactMap { section in
            guard let parsed = MemoryMarkdown.parseTaskSection(section), let date = parsed.date else { return nil }
            let body = section.trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = MemoryEntry(id: parsed.archive.taskID, kind: .taskArchive, date: date,
                                    line: MemoryMarkdown.headSentence(parsed.archive.instruction), body: body)
            return ParsedEntry(entry: entry, isComplete: parsed.isComplete)
        }
    }

    static func fileEntry(_ text: String, url: URL, kind: MemoryKind) -> MemoryEntry? {
        if kind == .day { return dayEntry(text, url: url) }
        if kind == .page { return pageEntry(text, url: url) }
        let id = url.deletingPathExtension().lastPathComponent
        guard isWellFormedFileID(id) else { return nil }
        let (fields, body) = MemoryMarkdown.split(file: text)
        guard let date = fields["时间"].flatMap(MemoryMarkdown.parseTimestamp) else { return nil }
        // 检查点的一行说明是「当前工作」头一句(日期由目录与候选清单那一行带出,不重复)
        let line = kind == .checkpointArchive
            ? MemoryMarkdown.currentWork(in: body) ?? MemoryMarkdown.headSentence(body)
            : MemoryMarkdown.headSentence(body)
        return MemoryEntry(id: id, kind: kind, date: date, line: line, body: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - 落盘(失败重试一次)

    private func prepare(_ folder: URL) throws {
        let fm = FileManager.default
        for url in [directory, folder] {
            // 新建的目录:父目录里多了一项,一并待刷
            if !fm.fileExists(atPath: url.path) { dirtyDirectories.insert(url.deletingLastPathComponent().path) }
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

    /// 追加一节:文件已有内容时先空一行。写失败先按原长度截回(不留半节)再重试;权限先收紧到 0600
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
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            do {
                try handle.write(contentsOf: Data(((end > 0 ? "\n" : "") + text).utf8))
            } catch {
                try? handle.truncate(atOffset: end)
                throw error
            }
        }
    }
}
