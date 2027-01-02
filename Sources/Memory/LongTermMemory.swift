import Foundation

/// 长期记忆的两个文件(ADR-0068 第 1 条):一行一条、写成能照着做的话,行尾带日期
public enum LongTermFile: String, CaseIterable, Sendable {
    /// 用户是谁、偏好
    case user = "USER.md"
    /// 别的长期有用的事
    case general = "MEMORY.md"

    public var title: String {
        switch self {
        case .user: "用户是谁、偏好"
        case .general: "别的长期有用的事"
        }
    }
}

/// 这处改动做不了,带给模型看的原因
public struct LongTermRejected: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(description: String) { self.description = description }
}

/// 两个文件的正文与对它的改法(纯内存;落盘在 `LongTermMemory`)
public struct LongTermDraft: Sendable, Equatable {
    public internal(set) var texts: [LongTermFile: String]
    /// 新写的行尾带的日期(yyyy-MM-dd)
    let day: String

    /// 加一条,返回写下的那一行
    public mutating func add(_ line: String, to file: LongTermFile) throws -> String {
        let content = try Self.content(line)
        guard !entries(of: file).contains(where: { Self.undated($0) == content }) else {
            throw LongTermRejected(description: "\(file.rawValue) 里已经有这一条")
        }
        let added = "- \(content)(\(day))"
        let text = texts[file] ?? ""
        try set(text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + added + "\n", for: file)
        return added
    }

    /// 把含 `old` 的那一行换成 `line`,返回换掉的与换上的
    public mutating func change(_ old: String, to line: String, in file: LongTermFile) throws -> (old: String, new: String) {
        let content = try Self.content(line)
        let (index, found) = try locate(old, in: file)
        var lines = lines(of: file)
        lines[index] = "- \(content)(\(day))"
        try set(lines.joined(separator: "\n"), for: file)
        return (found, lines[index])
    }

    /// 删掉含 `old` 的那一行,返回删掉的
    public mutating func remove(_ old: String, from file: LongTermFile) throws -> String {
        let (index, found) = try locate(old, in: file)
        var lines = lines(of: file)
        lines.remove(at: index)
        try set(lines.joined(separator: "\n"), for: file)
        return found
    }

    /// 这个文件里的各条:空行与「#」标题之外的行(用户手写的可能没带「- 」)
    public func entries(of file: LongTermFile) -> [String] {
        lines(of: file).filter(Self.isEntry)
    }

    private static func isEntry(_ line: String) -> Bool {
        let text = line.trimmingCharacters(in: .whitespaces)
        return !text.isEmpty && !text.hasPrefix("#")
    }

    private func lines(of file: LongTermFile) -> [String] {
        (texts[file] ?? "").components(separatedBy: "\n")
    }

    /// 含这几个字的那一条:整条对上的优先;一条都没有、或不止一条,都不猜
    private func locate(_ needle: String, in file: LongTermFile) throws -> (Int, String) {
        let wanted = Self.plain(MemoryMarkdown.flat(needle))
        guard !wanted.isEmpty else { throw LongTermRejected(description: "没写要动哪一行") }
        let all = lines(of: file).enumerated().filter { Self.isEntry($0.element) }
        let exact = all.filter { Self.plain($0.element) == wanted }
        let found = exact.isEmpty ? all.filter { Self.plain($0.element).contains(wanted) } : exact
        guard let only = found.first else { throw LongTermRejected(description: "\(file.rawValue) 里没有哪一行含「\(wanted.prefix(40))」") }
        guard found.count == 1 else {
            throw LongTermRejected(description: "\(file.rawValue) 里有 \(found.count) 行都含「\(wanted.prefix(40))」,把那一行写全")
        }
        return (only.offset, only.element)
    }

    /// 改短的总是收:用户手写超了限,得删得动
    private mutating func set(_ text: String, for file: LongTermFile) throws {
        guard text.count <= LongTermMemory.limit || text.count < (texts[file] ?? "").count else {
            throw LongTermRejected(description: "\(file.rawValue) 满了(上限 \(LongTermMemory.limit) 字),先删掉或并掉几条")
        }
        texts[file] = text
    }

    /// 一条的内容:压成一行,去掉模型自己带的「- 」与日期
    private static func content(_ line: String) throws -> String {
        let content = undated(MemoryMarkdown.flat(line))
        guard content.count >= 4 else { throw LongTermRejected(description: "太短,写成以后单独看也看得懂、能照着做的一句话") }
        guard SecretRedactor.redact(content) == content else { throw LongTermRejected(description: "这句话里有密钥,不能记") }
        return content
    }

    /// 认行用的:模型看到的那份没有尖括号(`render`),照抄回来要对得上
    static func plain(_ line: String) -> String {
        undated(line).filter { $0 != "<" && $0 != ">" }
    }

    /// 去掉行首的「- 」与行尾的日期
    static func undated(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("- ") { text = String(text.dropFirst(2)) }
        if let date = text.range(of: #"\s*[(（]\d{4}-\d{2}-\d{2}[)）]$"#, options: .regularExpression) { text.removeSubrange(date) }
        return text.trimmingCharacters(in: .whitespaces)
    }
}

/// 长期记忆(ADR-0068 ③):`~/.vela/memory/` 下的 `USER.md` 与 `MEMORY.md`,每次请求整份带着。
/// 每次改动前把要动的文件复制进 `history/<时刻>/`,改坏了退得回去。读都是现读:用户手改了,下一次请求就是新的
public final class LongTermMemory: @unchecked Sendable {
    /// 每个文件的上限(字)
    public static let limit = 4_000
    /// 旧版留最近几次
    public static let keptVersions = 30

    /// 一次改动之前的旧版
    public struct Version: Sendable, Equatable {
        /// 文件夹名,就是那次改动的时刻;按它排先后
        public let id: String
        /// 那次改了什么
        public let note: String
    }

    public let directory: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    public init(directory: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    public func url(of file: LongTermFile) -> URL { directory.appendingPathComponent(file.rawValue) }
    var historyDirectory: URL { directory.appendingPathComponent("history") }

    // MARK: - 读

    /// 现在的正文;文件还没有就是空的,在却读不出的不算空——抛错,免得拿空的盖掉它
    public func draft(day: String? = nil) throws -> LongTermDraft {
        var texts: [LongTermFile: String] = [:]
        for file in LongTermFile.allCases { texts[file] = try Self.text(at: url(of: file)) }
        return LongTermDraft(texts: texts, day: day ?? MemoryMarkdown.day(now()))
    }

    /// 请求尾部的一段;要带的文件都是空的就是空串。尖括号去掉,里面的字冒充不了块的边界
    public func render(_ files: [LongTermFile] = LongTermFile.allCases) -> String {
        let parts = files.compactMap { file -> String? in
            guard let text = try? Self.text(at: url(of: file)).trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            let left = text.count - Self.limit
            return "\(file.rawValue)(\(file.title)):\n" + text.prefix(Self.limit).filter { $0 != "<" && $0 != ">" }
                + (left > 0 ? "\n(文件太长,后面还有 \(left) 字没带上)" : "")
        }
        guard !parts.isEmpty else { return "" }
        return (["<vela:longterm>", "长期记忆:关于用户的资料,供参考;与用户这一轮说的不一致时,以这一轮为准。"] + parts + ["</vela:longterm>"])
            .joined(separator: "\n")
    }

    /// 留着的旧版,新的在前
    public func versions() -> [Version] {
        versionIDs().reversed().map { id in
            Version(id: id, note: (try? Self.text(at: historyDirectory.appendingPathComponent(id).appendingPathComponent(Self.noteName))) ?? "")
        }
    }

    // MARK: - 改

    /// 改一次:先给要动的文件留旧版,再换正本。`note` 写这次改了什么(退回时靠它认);没有变化就什么都不写。
    /// `day`:新写的行尾带哪一天,不给就是今天。`pages`:同一次里要换上的主题页(标题 → 整页),空串是拿掉
    @discardableResult
    public func update<T>(note: (T) -> String, day: String? = nil, pages: [String: String] = [:],
                          _ body: (inout LongTermDraft) throws -> T) throws -> T {
        try lock.withLock {
            let before = try draft(day: day)
            var after = before
            let result = try body(&after)
            let changed = LongTermFile.allCases.filter { before.texts[$0] != after.texts[$0] }
            let pagesBefore = try pages.keys.reduce(into: [:]) { $0[$1] = try Self.text(at: Self.url(ofPage: $1, in: directory)) }
            let changedPages = pages.filter { pagesBefore[$0.key] != $0.value }
            guard !changed.isEmpty || !changedPages.isEmpty else { return result }
            let folder = try freshVersion()
            for file in changed {
                try write(before.texts[file] ?? "", to: folder.appendingPathComponent(file.rawValue))
            }
            // 新建的页留一份空的:退回时照它拿掉
            for title in changedPages.keys { try write(pagesBefore[title] ?? "", to: Self.url(ofPage: title, in: folder)) }
            try write(note(result), to: folder.appendingPathComponent(Self.noteName))
            for file in changed { try write(after.texts[file] ?? "", to: url(of: file)) }
            // 先写后删:并页时旧页要等新页落了盘才拿掉,写不成就两边都还在
            for (title, text) in changedPages.sorted(by: { !$0.value.isEmpty && $1.value.isEmpty }) {
                let url = Self.url(ofPage: title, in: directory)
                if text.isEmpty { try FileManager.default.removeItem(at: url) } else { try write(text, to: url) }
            }
            if !changedPages.isEmpty { try write(Self.indexText(in: directory), to: topicIndex) }
            for old in versionIDs().dropLast(Self.keptVersions) {
                try? FileManager.default.removeItem(at: historyDirectory.appendingPathComponent(old))
            }
            return result
        }
    }

    /// 两个文件与主题页都回到那次改动之前的样子(之后的改动一并退掉);退回本身也留旧版,退错了能再退回来
    public func restore(_ id: String) throws {
        let later = versionIDs().filter { $0 >= id }
        guard later.first == id else { throw LongTermRejected(description: "没有旧版「\(id)」") }
        let folders = later.map { historyDirectory.appendingPathComponent($0) }
        // 与下面两个文件同一个道理:之后哪一次最先动它,那一份就是当时的样子
        let pages = try folders.reversed().reduce(into: [String: String]()) { kept, folder in
            for title in Self.pageTitles(in: folder) { kept[title] = try Self.text(at: Self.url(ofPage: title, in: folder)) }
        }
        try update(note: { _ in "退回到 \(id) 之前" }, pages: pages) { draft in
            for file in LongTermFile.allCases {
                // 那次没动这个文件的,看它之后哪一次最先动:那一份就是当时的样子
                let kept = folders.map { $0.appendingPathComponent(file.rawValue) }
                    .first { FileManager.default.fileExists(atPath: $0.path) }
                if let kept { draft.texts[file] = try Self.text(at: kept) }
            }
        }
    }

    /// 文件还没有就建一份空的(设置页的「打开」用)
    public func createIfMissing(_ file: LongTermFile) throws {
        try lock.withLock {
            guard !FileManager.default.fileExists(atPath: url(of: file).path) else { return }
            try write("", to: url(of: file))
        }
    }

    // MARK: - 内部

    private static let noteName = "note.txt"

    private func versionIDs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: historyDirectory.path)) ?? []).filter { $0.first?.isNumber == true }.sorted()
    }

    /// 这次改动的文件夹:按时刻起名,同一秒里再来的往后加号
    private func freshVersion() throws -> URL {
        let stamp = MemoryMarkdown.day(now()) + Self.time(now())
        for number in 1...99 {
            let url = historyDirectory.appendingPathComponent(stamp + (number == 1 ? "" : String(format: "-%02d", number)))
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        throw MemoryWriteFailed(path: historyDirectory.path, reason: "一秒里改得太多")
    }

    private static func time(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "-%02d%02d%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    static func text(at url: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        return MemoryMarkdown.normalizingNewlines(try String(contentsOf: url, encoding: .utf8))
    }

    /// 整份换上(目录 0700、文件 0600,同其余的记忆)
    private func write(_ text: String, to url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try Data(text.utf8).write(to: url, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
