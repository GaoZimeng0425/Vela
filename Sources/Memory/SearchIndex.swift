import Foundation
import GRDB

/// 索引里的来源类别(ADR-0053 决定 1):任务档案、检查点存档、笔记、每天一篇与主题页(ADR-0068)、会话原文
public enum SearchKind {
    public static let task = "task"
    public static let checkpoint = "checkpoint"
    public static let note = "note"
    public static let day = "day"
    public static let page = "page"
    public static let ledger = "ledger"
    public static let all = [task, checkpoint, note, day, page, ledger]
}

/// 一份要进索引的料(入库时再切词)
public struct SearchDocument: Sendable {
    public let kind: String
    /// 来源编号:记忆编号,或「会话号:账序号」
    public let sourceID: String
    public let day: Date
    /// 标题行(记忆条目的一行说明;会话原文没有)
    public let title: String
    /// 正文
    public let body: String
    /// 原文(给摘要用)
    public let raw: String

    public init(kind: String, sourceID: String, day: Date, title: String, body: String, raw: String) {
        self.kind = kind
        self.sourceID = sourceID
        self.day = day
        self.title = title
        self.body = body
        self.raw = raw
    }
}

/// 一份在盘上的源(记忆文件或会话 JSONL),按(修改时间、大小)记账
public struct SearchSource: Sendable, Equatable {
    public let key: String
    public let modified: Double
    public let size: Int

    public init(key: String, modified: Double, size: Int) {
        self.key = key
        self.modified = modified
        self.size = size
    }
}

/// 查出的一条
public struct SearchHit: Sendable, Equatable {
    public let kind: String
    public let sourceID: String
    public let day: Date
    public let title: String
    /// 原文
    public let raw: String
}

/// 全文检索索引(ADR-0053 决定 1):一张 FTS5 表(标题、切过词的正文进索引;标题原文、原文、类别、来源编号、
/// 所属源、日期只存不索引)+ 一张对账表。库文件随时可删,删了下次 `reconcile` 按空库重建。
public final class SearchIndex: Sendable {
    /// 库文件的地址(内存库为 nil)
    public let url: URL?
    private let db: DatabaseQueue

    /// 打开(必要时新建)库文件;目录不存在先建。
    /// 权限先收紧到 0600 再落库:SQLite 新建的库默认 0644,这里先放一个 0600 的空文件让它落到已有文件上;
    /// 伴生 -wal/-shm 由 SQLite 建,写入后由 `tightenPermissions` 再收一遍(与记忆文件、会话 JSONL 同一口径)
    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } else {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        db = try DatabaseQueue(path: url.path)
        self.url = url
        try Self.migrator.migrate(db)
        Self.tightenPermissions(of: url)
    }

    /// 主文件与伴生 -wal/-shm 收紧到 0600;不在的跳过
    static func tightenPermissions(of url: URL) {
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path + suffix)
        }
    }

    /// 内存库(测试用)
    public convenience init() throws {
        try self.init(queue: DatabaseQueue())
    }

    private init(queue: DatabaseQueue) throws {
        db = queue
        url = nil
        try Self.migrator.migrate(queue)
    }

    private static let migrator: DatabaseMigrator = {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-history-fts5") { db in
            try db.execute(sql: """
            CREATE VIRTUAL TABLE history USING fts5(
                title, body,
                heading UNINDEXED, raw UNINDEXED, kind UNINDEXED, source UNINDEXED, origin UNINDEXED, day UNINDEXED
            );
            CREATE TABLE search_source (key TEXT PRIMARY KEY, modified REAL NOT NULL, size INTEGER NOT NULL);
            """)
        }
        return migrator
    }()

    // MARK: - 查询前对账(决定 4)

    /// 把库对齐到 `sources`:变了的与新增的交给 `rebuild` 现取料重建,消失的删行,其余沿用。
    /// `rebuild` 在事务外跑(读文件、解析会话都可能慢);一份源的行与记账同一次事务写入。
    /// `rebuild` 给 nil = 这份源这会儿读不出(常是暂时的):不记账,下次搜索再试,旧的账与行原样沿用。
    /// 料是调用方给的,抹没抹密钥由调用方负责(与落盘同一套规则,索引只该见到占位符)。
    /// 逐源之间看一眼取消:取消就停在那里,已做完的源各自落账,下一源不开始。
    /// 返回(重建了哪些源、删了哪些源)。
    @discardableResult
    public func reconcile(_ sources: [SearchSource],
                          rebuild: @Sendable (String) async -> [SearchDocument]?) async throws -> (rebuilt: [String], removed: [String]) {
        let recorded = try await db.read { db -> [String: SearchSource] in
            let rows = try Row.fetchAll(db, sql: "SELECT key, modified, size FROM search_source")
            return Dictionary(rows.map { ($0["key"], SearchSource(key: $0["key"], modified: $0["modified"], size: $0["size"])) },
                              uniquingKeysWith: { first, _ in first })
        }
        let wanted = Dictionary(sources.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let removed = recorded.keys.filter { wanted[$0] == nil }.sorted()
        for key in removed {
            if Task.isCancelled { break }
            try await removeSource(key)
        }
        var rebuilt: [String] = []
        for source in sources.sorted(by: { $0.key < $1.key }) {
            if Task.isCancelled { break }
            if let old = recorded[source.key], old.modified == source.modified, old.size == source.size { continue }
            guard let documents = await rebuild(source.key) else { continue }
            try await replace(source: source, documents: documents)
            rebuilt.append(source.key)
        }
        if let url { Self.tightenPermissions(of: url) }
        return (rebuilt, removed)
    }

    /// 删一份源:它的行与记账一起删
    private func removeSource(_ key: String) async throws {
        try await db.write { db in
            try db.execute(sql: "DELETE FROM history WHERE origin = ?", arguments: [key])
            try db.execute(sql: "DELETE FROM search_source WHERE key = ?", arguments: [key])
        }
    }

    /// 整份重写一个源的行
    private func replace(source: SearchSource, documents: [SearchDocument]) async throws {
        try await db.write { db in
            try db.execute(sql: "DELETE FROM history WHERE origin = ?", arguments: [source.key])
            try db.execute(sql: "INSERT OR REPLACE INTO search_source (key, modified, size) VALUES (?, ?, ?)",
                           arguments: [source.key, source.modified, source.size])
            for document in documents {
                try db.execute(sql: """
                INSERT INTO history (title, body, heading, raw, kind, source, origin, day) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [SearchTokenizer.tokens(of: document.title).joined(separator: " "),
                                 SearchTokenizer.tokens(of: document.body).joined(separator: " "),
                                 document.title, document.raw, document.kind, document.sourceID, source.key,
                                 document.day.timeIntervalSince1970])
            }
        }
    }

    // MARK: - 查询(决定 3)

    /// 按词搜:每个词切出的两字组(或西文词)作短语保持字面连续,词与词之间「或」;
    /// `bm25` 排,都命中的排前;类别与时间范围在普通列上过滤。`kinds` 空 = 不限;不认识的类别忽略。
    public func search(terms: [String], kinds: Set<String> = [], between start: Date, and end: Date,
                       limit: Int = 40) throws -> [SearchHit] {
        let phrases = terms.map(Self.phrase).filter { !$0.isEmpty }
        guard !phrases.isEmpty else { return [] }
        let wanted = SearchKind.all.filter { kinds.contains($0) }
        // wanted 取自固定集合,内联安全
        let kindSQL = wanted.isEmpty ? "" : " AND kind IN (\(wanted.map { "'\($0)'" }.joined(separator: ", ")))"
        let sql = """
        SELECT heading, raw, kind, source, day, bm25(history) AS rank FROM history
        WHERE history MATCH ? AND day >= ? AND day <= ?\(kindSQL)
        ORDER BY rank, day DESC LIMIT ?
        """
        let arguments: StatementArguments = [phrases.joined(separator: " OR "), start.timeIntervalSince1970,
                                             end.timeIntervalSince1970, limit]
        return try db.read { db in
            try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
                SearchHit(kind: row["kind"] ?? "", sourceID: row["source"] ?? "", day: Date(timeIntervalSince1970: row["day"] ?? 0),
                          title: row["heading"] ?? "", raw: row["raw"] ?? "")
            }
        }
    }

    /// 一个词的 FTS5 短语:切出的词用空格连起来放在引号里(字面连续);引号转义
    static func phrase(_ term: String) -> String {
        let tokens = SearchTokenizer.tokens(of: term)
        guard !tokens.isEmpty else { return "" }
        return "\"" + tokens.joined(separator: " ").replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - 摘要(决定 5)

    /// 原文里第一处命中前后的摘要(命中前后各约 `radius` 字,截断处加省略号)。
    /// 直接找不到时在折叠过的文本(小写、NFKC)上找,摘出来的是折叠后的;都没有给开头一段。
    public static func snippet(terms: [String], in raw: String, radius: Int = 60) -> String {
        guard !raw.isEmpty else { return raw }
        var needles: [String] = []
        for term in terms {
            needles.append(term)
            needles += SearchTokenizer.tokens(of: term)
        }
        needles = needles.filter { !$0.isEmpty }
        func locate(in text: String, caseInsensitive: Bool) -> (text: String, range: Range<String.Index>)? {
            var found: Range<String.Index>?
            for needle in needles {
                guard let range = text.range(of: needle, options: caseInsensitive ? [.caseInsensitive] : []) else { continue }
                if found == nil || range.lowerBound < found!.lowerBound { found = range }
            }
            return found.map { (text, $0) }
        }
        func cut(_ text: String, _ range: Range<String.Index>) -> String {
            let start = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(range.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
            var snippet = String(text[start..<end])
            if start > text.startIndex { snippet = "…" + snippet }
            if end < text.endIndex { snippet += "…" }
            return snippet
        }
        if let found = locate(in: raw, caseInsensitive: true) { return cut(found.text, found.range) }
        let folded = raw.precomposedStringWithCompatibilityMapping.lowercased()
        if let found = locate(in: folded, caseInsensitive: false) { return cut(found.text, found.range) }
        var head = String(folded.prefix(radius * 2))
        if folded.count > radius * 2 { head += "…" }
        return head
    }
}
