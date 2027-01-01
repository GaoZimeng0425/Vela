import Foundation
import GRDB

/// 一次投递的状态:待取 / 已取 / 出错(ADR-0023 第 10 节第 3 条)
public enum DeliveryState: String, Sendable, Equatable, Codable {
    case pending
    case taken
    case failed
}

/// 一次投递 = 一条事件到一个节点的记录;出错时带原因
public struct Delivery: Sendable, Equatable {
    public let node: String
    public let seq: Int
    public let state: DeliveryState
    public let reason: String?

    public init(node: String, seq: Int, state: DeliveryState, reason: String? = nil) {
        self.node = node
        self.seq = seq
        self.state = state
        self.reason = reason
    }
}

/// 读不出的一条事件(如 body 不是合法 JSON):带序号报错、跳过,其余照常(第 10 节第 4 条)。
/// 读导出文件时 seq 可能未知(整行坏掉),此时原因里带行号。
public struct UnreadableEvent: Sendable, Equatable {
    public let seq: Int?
    public let reason: String
}

/// 一次查询的结果:读得出的事件(按 seq 升序)+ 读不出的条目
public struct EventQueryResult: Sendable, Equatable {
    public let events: [SubscriberEvent]
    public let unreadable: [UnreadableEvent]
}

/// 一类事件收到过没有、近来收到多少
public struct EventTally: Sendable, Equatable {
    public let latest: Date?
    public let recent: Int

    public init(latest: Date?, recent: Int) {
        self.latest = latest
        self.recent = recent
    }
}

/// 一类事件正文顶层的一个字段是程序写的编号、不是密钥,落库前抹密钥时放过它。
/// 哪些字段算由应用给(EventCore 不认识事件里装的是什么)
public struct ProgramField: Sendable, Equatable {
    /// 事件类型模式,写法同路由表(精确或「前缀.*」)
    public let type: String
    public let field: String

    public init(type: String, field: String) {
        self.type = type
        self.field = field
    }
}

/// 事件日志库(ADR-0023 第 10 节):SQLite(经 GRDB)。
/// 表 event(盖过章的事件)、delivery(每条事件到每个节点的投递)、cursor(每个节点处理到的序号)。
/// 一件事一次事务;去重靠 (source, id) 唯一索引;序号 = 库中最大 seq + 1;启动不全量读回。
public final class EventStore: Sendable {
    let db: DatabaseQueue
    /// 启动界线:打开库时库里最大的序号;不大于它的记录是上次进程留下的(第 10 节第 5 条)
    public let startupBoundary: Int
    /// 落库前对 `summary` 与 `body` 字符串做的改写(ADR-0023 第 11 节);nil = 原样落库。装配根传
    /// `SecretRedactor.redact`(与记忆、会话记录同一套规则);EventCore 不认识 Memory,只认这个闭包
    private let textRedactor: (@Sendable (String) -> String)?
    /// 抹的时候放过的正文字段(见 `ProgramField`);缺省为空
    private let programFields: [ProgramField]
    /// 写入提交后的通知(见 `changes()`):只留最新一次,订阅方慢时合并成一次
    let writes = ChangeBroadcast<Void>(buffering: .bufferingNewest(1))

    /// 打开(必要时新建)日志库文件;目录不存在会先建。
    /// WAL + synchronous=NORMAL:每次事务只追加 -wal,不再反复建删 -journal;忙时最多等 2 秒。
    public convenience init(url: URL, textRedactor: (@Sendable (String) -> String)? = nil,
                            programFields: [ProgramField] = []) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.journalMode = .wal
        configuration.busyMode = .timeout(2)
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        try self.init(queue: DatabaseQueue(path: url.path, configuration: configuration), textRedactor: textRedactor,
                      programFields: programFields)
    }

    /// 内存库(只给测试用;进程退出即丢,组装根不拿它兜底——没落盘就不投递)
    public static func inMemory(textRedactor: (@Sendable (String) -> String)? = nil,
                                programFields: [ProgramField] = []) -> EventStore {
        do {
            return try EventStore(queue: DatabaseQueue(), textRedactor: textRedactor, programFields: programFields)
        } catch {
            preconditionFailure("内存日志库打不开:\(error)")
        }
    }

    private init(queue: DatabaseQueue, textRedactor: (@Sendable (String) -> String)?, programFields: [ProgramField]) throws {
        db = queue
        self.textRedactor = textRedactor
        self.programFields = programFields
        try Self.migrator.migrate(queue)
        startupBoundary = try queue.read { try Self.maxSeq($0) }
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-events-deliveries-cursors") { db in
            try db.execute(sql: """
            CREATE TABLE event (
                seq INTEGER PRIMARY KEY,
                source TEXT NOT NULL,
                id TEXT NOT NULL,
                type TEXT NOT NULL,
                subject TEXT,
                summary TEXT NOT NULL,
                body TEXT NOT NULL,
                link TEXT,
                occurredAt DOUBLE NOT NULL,
                recordedAt DOUBLE NOT NULL,
                hops INTEGER NOT NULL,
                rootSeq INTEGER NOT NULL
            );
            CREATE UNIQUE INDEX event_source_id ON event(source, id);
            CREATE INDEX event_type ON event(type);
            CREATE INDEX event_rootSeq ON event(rootSeq);
            CREATE TABLE delivery (
                node TEXT NOT NULL,
                seq INTEGER NOT NULL REFERENCES event(seq),
                state TEXT NOT NULL,
                reason TEXT,
                PRIMARY KEY (node, seq)
            );
            CREATE INDEX delivery_node_state ON delivery(node, state, seq);
            CREATE TABLE cursor (
                node TEXT PRIMARY KEY,
                seq INTEGER NOT NULL
            );
            """)
        }
        return migrator
    }

    private static func maxSeq(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT MAX(seq) FROM event") ?? 0
    }

    // MARK: - 写入

    /// 只读的变更通知:收下事件提交后推一次(重复的事件不推);记已取 / 出错每调一次都推(哪怕那条投递不存在、没改到行);
    /// 批量记出错改了行才推。订阅方没来得及取时合并成一次(只留最新一次)——只是「变了」,现状由订阅方自己读。
    /// 多个订阅方各自一条流;取消订阅即注销;日志库释放时流结束
    public func changes() -> AsyncStream<Void> {
        writes.subscribe()
    }

    /// 一次事务:去重 → 取序号 → 写 event + 它的全部 delivery(待取)。
    /// 返回盖过章的事件;同 (source, id) 已收过返回 nil(不占序号)。其他失败抛错,什么都没写。
    /// rootSeq 为 nil = 入口事件,根就是自己。
    /// 落库前抹密钥(ADR-0023 第 11 节):`summary` 与 `body` 的字符串叶子过一遍 `textRedactor`,写进库里的这份是占位符;
    /// 返回的盖章事件仍是原值——内存里的流转、来源手里的回执不受影响。旧数据不回溯。
    func append(
        _ event: SourceEvent, source: String, hops: Int, rootSeq: Int?,
        recordedAt: TimeInterval, targets: [String]
    ) throws -> SubscriberEvent? {
        let summary = textRedactor.map { $0(event.summary) } ?? event.summary
        let redacted = textRedactor.map { Self.redactLeaves(event.body, with: $0) } ?? event.body
        let bodyValue = keepingProgramFields(of: event, in: redacted)
        let body = try String(decoding: JSONEncoder().encode(bodyValue), as: UTF8.self)
        do {
            let stamped = try db.write { db -> SubscriberEvent? in
                let duplicate = try Bool.fetchOne(db, sql: "SELECT 1 FROM event WHERE source = ? AND id = ?",
                                                  arguments: [source, event.id]) ?? false
                guard !duplicate else { return nil }
                let seq = try Self.maxSeq(db) + 1
                let stamped = SubscriberEvent(event, source: source, seq: seq, recordedAt: recordedAt,
                                              hops: hops, rootSeq: rootSeq ?? seq)
                try db.execute(sql: """
                INSERT INTO event (seq, source, id, type, subject, summary, body, link, occurredAt, recordedAt, hops, rootSeq)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    seq, source, stamped.id, stamped.type, stamped.subject, summary, body,
                    stamped.link?.absoluteString, stamped.occurredAt, recordedAt, hops, stamped.rootSeq,
                ])
                for node in targets {
                    try db.execute(sql: "INSERT INTO delivery (node, seq, state) VALUES (?, ?, ?)",
                                   arguments: [node, seq, DeliveryState.pending.rawValue])
                }
                return stamped
            }
            if stamped != nil { writes.send(()) }
            return stamped
        } catch let error as DatabaseError where error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE {
            return nil // 并发写入撞上唯一索引:同样算重复
        }
    }

    /// 名单里的字段放回原值
    private func keepingProgramFields(of event: SourceEvent, in redacted: JSON) -> JSON {
        guard case .object(let original) = event.body, case .object(var fields) = redacted else { return redacted }
        for kept in programFields where TypePattern.matches(kept.type, type: event.type) {
            if let value = original[kept.field] { fields[kept.field] = value }
        }
        return .object(fields)
    }

    /// 对 body 的所有字符串叶子过一遍抹除器(ADR-0023 第 11 节):解码后再逐叶子改写、最后整体编码——
    /// 不在编码后的 JSON 文本上直接替换:键名、转义(`\uXXXX`)、JSON 结构不会被伤到。键名、数字、布尔、null 不动。
    private static func redactLeaves(_ value: JSON, with redactor: @Sendable (String) -> String) -> JSON {
        switch value {
        case .null, .bool, .number: return value
        case .string(let text): return .string(redactor(text))
        case .array(let items): return .array(items.map { redactLeaves($0, with: redactor) })
        case .object(let fields): return .object(fields.mapValues { redactLeaves($0, with: redactor) })
        }
    }

    /// 记「已取」:节点已把这条事件接到手里;处理位置走到这条
    public func markTaken(node: String, seq: Int) throws {
        try mark(node: node, seq: seq, state: .taken, reason: nil)
    }

    /// 记「出错」并带原因;处理位置同样走过去(隔这一条,不挡后面)
    public func markFailed(node: String, seq: Int, reason: String) throws {
        try mark(node: node, seq: seq, state: .failed, reason: reason)
    }

    private func mark(node: String, seq: Int, state: DeliveryState, reason: String?) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE delivery SET state = ?, reason = ? WHERE node = ? AND seq = ?",
                           arguments: [state.rawValue, reason, node, seq])
            try db.execute(sql: """
            INSERT INTO cursor (node, seq) VALUES (?, ?)
            ON CONFLICT(node) DO UPDATE SET seq = MAX(seq, excluded.seq)
            """, arguments: [node, seq])
        }
        writes.send(())
    }

    /// 把某节点不大于 boundary 的「待取」全记「出错」(如「进程重启时丢弃」);返回改了几条。
    /// 处理位置走到其中最大的那条。
    @discardableResult
    public func failPending(node: String, upTo boundary: Int, reason: String) throws -> Int {
        let changed = try db.write { db in
            let seqs = try Int.fetchAll(db, sql: "SELECT seq FROM delivery WHERE node = ? AND state = ? AND seq <= ?",
                                        arguments: [node, DeliveryState.pending.rawValue, boundary])
            guard let last = seqs.max() else { return 0 }
            try db.execute(sql: "UPDATE delivery SET state = ?, reason = ? WHERE node = ? AND state = ? AND seq <= ?",
                           arguments: [DeliveryState.failed.rawValue, reason, node, DeliveryState.pending.rawValue, boundary])
            try db.execute(sql: """
            INSERT INTO cursor (node, seq) VALUES (?, ?)
            ON CONFLICT(node) DO UPDATE SET seq = MAX(seq, excluded.seq)
            """, arguments: [node, last])
            return seqs.count
        }
        if changed > 0 { writes.send(()) }
        return changed
    }

    // MARK: - 读投递

    /// 某节点的投递记录(按 seq 升序);states 为 nil = 不论状态
    public func deliveries(for node: String, fromSeq: Int = 0, states: Set<DeliveryState>? = nil) throws -> [Delivery] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT node, seq, state, reason FROM delivery WHERE node = ? AND seq >= ? ORDER BY seq",
                             arguments: [node, fromSeq])
                .compactMap(Self.delivery)
                .filter { states?.contains($0.state) ?? true }
        }
    }

    /// 某节点还有没有待取的投递:只问有没有,不把旧投递读出来
    public func hasPendingDelivery(for node: String) throws -> Bool {
        try db.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM delivery WHERE node = ? AND state = ?)",
                              arguments: [node, DeliveryState.pending.rawValue]) ?? false
        }
    }

    /// 某节点的处理位置(还没处理过 = nil,接着取时视为 0)
    public func cursor(for node: String) throws -> Int? {
        try db.read { try Int.fetchOne($0, sql: "SELECT seq FROM cursor WHERE node = ?", arguments: [node]) }
    }

    /// 取件循环用:投递记录连同事件一起读出;读不出的事件在 event 位置给原因
    func deliveryBatch(for node: String, fromSeq: Int, onlyPending: Bool, limit: Int) throws
        -> [(delivery: Delivery, event: Result<SubscriberEvent, UnreadableEventError>)] {
        try db.read { db in
            let filter = onlyPending ? "AND d.state = '\(DeliveryState.pending.rawValue)'" : ""
            let rows = try Row.fetchAll(db, sql: """
            SELECT d.node, d.state, d.reason, e.* FROM delivery d JOIN event e ON e.seq = d.seq
            WHERE d.node = ? AND d.seq >= ? \(filter) ORDER BY d.seq LIMIT ?
            """, arguments: [node, fromSeq, limit])
            return rows.compactMap { row in
                guard let delivery = Self.delivery(row) else { return nil }
                return (delivery, Result { try Self.event(row) }.mapError { $0 as? UnreadableEventError ?? .init(reason: "\($0)") })
            }
        }
    }

    private static func delivery(_ row: Row) -> Delivery? {
        guard let state = DeliveryState(rawValue: row["state"] ?? "") else { return nil }
        return Delivery(node: row["node"], seq: row["seq"], state: state, reason: row["reason"])
    }

    // MARK: - 查询与导出(第 10 节第 7 条)

    /// 按序号区间
    public func events(in seqs: ClosedRange<Int>) throws -> EventQueryResult {
        try query("WHERE seq BETWEEN ? AND ?", [seqs.lowerBound, seqs.upperBound])
    }

    /// 按类型(精确或「前缀.*」通配,与路由同一套规则)。
    /// 通配写成区间条件(> "前缀." 且 < "前缀/",'/' 是 '.' 的下一个字符)以走 type 索引,
    /// 按字节比较,不受字素计数影响。
    public func events(ofType pattern: String) throws -> EventQueryResult {
        let (condition, arguments) = Self.typeCondition(pattern)
        return try query("WHERE \(condition)", arguments)
    }

    private static func typeCondition(_ pattern: String) -> (String, StatementArguments) {
        guard let prefix = TypePattern.wildcardPrefix(pattern) else { return ("type = ?", [pattern]) }
        return ("type > ? AND type < ?", [prefix, String(prefix.dropLast()) + "/"])
    }

    /// 这类事件的编号(subject),不读正文:只要编号时,几百兆的正文不必进内存
    public func subjects(ofType pattern: String) throws -> Set<String> {
        let (condition, arguments) = Self.typeCondition(pattern)
        let sql = "SELECT subject FROM event WHERE \(condition) AND subject IS NOT NULL"
        return try db.read { try String.fetchSet($0, sql: sql, arguments: arguments) }
    }

    /// 这类事件最近一件什么时候收下的(一件也没有为 nil)、`since` 之后收下几件。不读正文
    public func tally(ofType pattern: String, since: Date) throws -> EventTally {
        let (condition, arguments) = Self.typeCondition(pattern)
        let sql = "SELECT MAX(recordedAt) AS latest, COUNT(CASE WHEN recordedAt >= ? THEN 1 END) AS recent FROM event WHERE \(condition)"
        return try db.read { db in
            let row = try Row.fetchOne(db, sql: sql, arguments: [since.timeIntervalSince1970] + arguments)
            let latest: Double? = row?["latest"]
            return EventTally(latest: latest.map(Date.init(timeIntervalSince1970:)), recent: row?["recent"] ?? 0)
        }
    }

    /// 按根事件序号:一次完整流转
    public func events(rootSeq: Int) throws -> EventQueryResult {
        try query("WHERE rootSeq = ?", [rootSeq])
    }

    private func query(_ condition: String, _ arguments: StatementArguments) throws -> EventQueryResult {
        let rows = try db.read { try Row.fetchAll($0, sql: "SELECT * FROM event \(condition) ORDER BY seq", arguments: arguments) }
        var events: [SubscriberEvent] = []
        var unreadable: [UnreadableEvent] = []
        for row in rows {
            do {
                events.append(try Self.event(row))
            } catch {
                unreadable.append(UnreadableEvent(seq: row["seq"], reason: (error as? UnreadableEventError)?.reason ?? "\(error)"))
            }
        }
        return EventQueryResult(events: events, unreadable: unreadable)
    }

    /// 一行 → 事件;body 不是合法 JSON、link 不是合法 URL 抛 UnreadableEventError。
    /// 只覆盖这两处内容解码;列类型错位(如 seq 存成文本)不在范围内,GRDB 会直接判致命错误。
    static func event(_ row: Row) throws -> SubscriberEvent {
        let seq: Int = row["seq"]
        let bodyText: String = row["body"] ?? ""
        let body: JSON
        do {
            body = try JSONDecoder().decode(JSON.self, from: Data(bodyText.utf8))
        } catch {
            throw UnreadableEventError(reason: "第 \(seq) 条事件的 body 不是合法 JSON")
        }
        var link: URL?
        if let text: String = row["link"] {
            guard let url = URL(string: text) else { throw UnreadableEventError(reason: "第 \(seq) 条事件的 link 不是合法 URL") }
            link = url
        }
        guard let id: String = row["id"], let type: String = row["type"], let source: String = row["source"] else {
            throw UnreadableEventError(reason: "第 \(seq) 条事件缺字段")
        }
        let content = SourceEvent(id: id, type: type, subject: row["subject"], summary: row["summary"] ?? "",
                                  body: body, link: link, occurredAt: row["occurredAt"] ?? 0)
        return SubscriberEvent(content, source: source, seq: seq, recordedAt: row["recordedAt"] ?? 0,
                               hops: row["hops"] ?? 0, rootSeq: row["rootSeq"] ?? seq)
    }

    /// 导出:每行一条 SubscriberEvent 的 JSON(给测试喂看板、线上排查)。返回导出的那批(含读不出的条目)。
    @discardableResult
    public func export(_ result: EventQueryResult, to url: URL) throws -> EventQueryResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for event in result.events {
            data.append(try encoder.encode(event))
            data.append(0x0A)
        }
        try data.write(to: url, options: .atomic)
        return result
    }

    @discardableResult
    public func export(seqs: ClosedRange<Int>, to url: URL) throws -> EventQueryResult {
        try export(events(in: seqs), to: url)
    }

    @discardableResult
    public func export(rootSeq: Int, to url: URL) throws -> EventQueryResult {
        try export(events(rootSeq: rootSeq), to: url)
    }

    /// 读入导出文件;坏行带行号报出、跳过
    public static func readExport(_ url: URL) throws -> EventQueryResult {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        var events: [SubscriberEvent] = []
        var unreadable: [UnreadableEvent] = []
        // 保留空行参与计数,报出的行号与文件里一致;空行本身跳过
        for (index, line) in data.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() where !line.isEmpty {
            do {
                events.append(try decoder.decode(SubscriberEvent.self, from: Data(line)))
            } catch {
                let seq = (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])?["seq"] as? Int
                unreadable.append(UnreadableEvent(seq: seq, reason: "导出文件第 \(index + 1) 行读不出"))
            }
        }
        return EventQueryResult(events: events, unreadable: unreadable)
    }
}

/// 一行事件读不出的原因(内部用,对外经 UnreadableEvent 报出)
struct UnreadableEventError: Error, Equatable {
    let reason: String
}
