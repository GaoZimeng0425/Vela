import AgentCore
import Foundation
import SessionCore

/// 若干次请求加起来的用量。输入含命中缓存的那部分,口径同 `TokenUsage`
public struct UsageTally: Codable, Sendable, Equatable {
    public let requests: Int
    /// 其中没报用量的次数
    public let unreported: Int
    public let input: Int
    public let output: Int
    public let cachedInput: Int
    /// 报了缓存的那些请求的输入:算命中率只拿它当分母
    public let cacheReportedInput: Int

    public static let zero = UsageTally(requests: 0, unreported: 0, input: 0, output: 0, cachedInput: 0, cacheReportedInput: 0)

    public init(requests: Int, unreported: Int, input: Int, output: Int, cachedInput: Int, cacheReportedInput: Int) {
        self.requests = requests
        self.unreported = unreported
        self.input = input
        self.output = output
        self.cachedInput = cachedInput
        self.cacheReportedInput = cacheReportedInput
    }

    /// 一次请求;没报用量的只计次数
    public init(_ usage: AgentCore.TokenUsage?) {
        self.init(requests: 1, unreported: usage == nil ? 1 : 0, input: usage?.input ?? 0, output: usage?.output ?? 0,
                  cachedInput: usage?.cachedInput ?? 0, cacheReportedInput: usage?.cachedInput == nil ? 0 : usage?.input ?? 0)
    }

    public var total: Int { input + output }

    /// 命中缓存的占比;一次都没报缓存为 nil
    public var cachedFraction: Double? {
        guard cacheReportedInput > 0 else { return nil }
        return AgentCore.TokenUsage(input: cacheReportedInput, output: 0, cachedInput: cachedInput).cachedFraction
    }

    public static func + (lhs: UsageTally, rhs: UsageTally) -> UsageTally {
        UsageTally(requests: lhs.requests + rhs.requests, unreported: lhs.unreported + rhs.unreported,
                   input: lhs.input + rhs.input, output: lhs.output + rhs.output,
                   cachedInput: lhs.cachedInput + rhs.cachedInput,
                   cacheReportedInput: lhs.cacheReportedInput + rhs.cacheReportedInput)
    }

    public static func += (lhs: inout UsageTally, rhs: UsageTally) { lhs = lhs + rhs }
}

/// 每日账的一行:哪天、哪个模型、做什么用,一共多少
public struct UsageRow: Codable, Sendable, Equatable {
    public enum Use: String, Codable, Sendable {
        case dialogue, task
        /// 压缩时写摘要
        case summary
        /// 看屏幕、看图。会话记录里没有,发请求时记
        case vision
        /// 梦境(ADR-0068),也是发请求时记
        case dream
    }

    /// 本地日期,yyyy-MM-dd
    public let day: String
    public let model: String
    public let use: Use
    public let tally: UsageTally

    public init(day: String, model: String, use: Use, tally: UsageTally) {
        self.day = day
        self.model = model
        self.use = use
        self.tally = tally
    }

    public static func day(of date: Date, in zone: TimeZone = .current) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: zone).year().month().day())
    }
}

/// 模型用量的每日账(ADR-0071),存在 `~/.vela/usage-days.json`:只有数字,不清理。
/// 会话记录只留 30 天,所以打开「用量」页时、清理旧会话之前各重算一遍。与听写的 `UsageStats` 无关
public actor UsageDays {
    private struct Key: Hashable {
        let day: String
        let model: String
        let use: UsageRow.Use
    }

    private typealias Book = [Key: UsageTally]

    private let url: URL
    private lazy var book = Self.load(url)
    /// 没变过的会话不重读
    private var counted: [SessionId: (revision: SessionPersistenceRevision, book: Book)] = [:]

    public init(url: URL) {
        self.url = url
    }

    public func rows() -> [UsageRow] { Self.rows(of: book) }

    /// 会话记录里没有的请求,发完当场记一笔
    public func add(_ usage: AgentCore.TokenUsage?, model: String, use: UsageRow.Use, at date: Date = Date()) {
        book[Key(day: UsageRow.day(of: date), model: model, use: use), default: .zero] += UsageTally(usage)
        save()
    }

    /// 从会话记录重算。同一行取次数多的那份:会话被清掉之后重算出来的只会变少
    public func recount(from sessions: AgentSessions) async {
        var fresh: Book = [:]
        for snapshot in await sessions.listed() {
            guard let part = await count(snapshot, in: sessions) else { continue }
            fresh.merge(part, uniquingKeysWith: +)
        }
        let merged = book.merging(fresh) { old, new in new.requests >= old.requests ? new : old }
        guard merged != book else { return }
        book = merged
        save()
    }

    private func count(_ snapshot: SessionPersistenceSnapshot, in sessions: AgentSessions) async -> Book? {
        let id = snapshot.header.id
        // 活着的会话有还没写盘的事件,每次都数
        let isLive = sessions.store.get(id) != nil
        if !isLive, let known = counted[id], known.revision == snapshot.revision { return known.book }
        do {
            let events = try await sessions.events(of: id, ownOnly: true)
            let book = Self.count(events, isTask: snapshot.header.vela?.kind == AgentSessions.taskKind)
            if !isLive { counted[id] = (snapshot.revision, book) }
            return book
        } catch {
            DebugLog.write("算用量时会话 \(id) 读不出来:\(error)")
            return nil
        }
    }

    private static func count(_ events: [SessionEvent], isTask: Bool) -> Book {
        events.reduce(into: [:]) { book, event in
            let (model, use, usage): (String, UsageRow.Use, SessionCore.TokenUsage?)
            switch event.data {
            // 外部 agent 用的是它自己的账号,不算 Vela 的请求
            case .assistantMessage(let reply) where event.surfaceOp == .append && reply.message.source.provider != ExternalAgentRun.provider:
                (model, use, usage) = (reply.message.source.model, isTask ? .task : .dialogue, reply.usage)
            case .compactionSummary(let summary):
                (model, use, usage) = (summary.model, .summary, summary.usage)
            default: return
            }
            let day = UsageRow.day(of: Date(timeIntervalSince1970: Double(event.time) / 1000))
            book[Key(day: day, model: model, use: use), default: .zero] += UsageTally(usage.map(SessionRequestAssembly.usage))
        }
    }

    // MARK: - 存取

    private static func load(_ url: URL) -> Book {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        do {
            let rows = try JSONDecoder().decode([UsageRow].self, from: Data(contentsOf: url))
            return Dictionary(rows.map { (Key(day: $0.day, model: $0.model, use: $0.use), $0.tally) }, uniquingKeysWith: +)
        } catch {
            // 坏了就从会话记录重建;坏的那份留在旁边,30 天以前的数只有它有
            DebugLog.write("用量的每日账读不懂,重建:\(error)")
            let aside = url.appendingPathExtension("bad")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: url, to: aside)
            return [:]
        }
    }

    private static func rows(of book: Book) -> [UsageRow] {
        book.map { UsageRow(day: $0.key.day, model: $0.key.model, use: $0.key.use, tally: $0.value) }
            .sorted { ($0.day, $0.model, $0.use.rawValue) < ($1.day, $1.model, $1.use.rawValue) }
    }

    private func save() {
        do {
            try JSONEncoder().encode(Self.rows(of: book)).write(to: url, options: .atomic)
        } catch {
            DebugLog.write("用量的每日账没存下:\(error)")
        }
    }
}
