import Foundation
import AgentCore

// 盘上的各本账(ADR-0032):当前这本,加上「重新开始」与切回旧对话归档的旧账。一本账由它最新一段(头)沿 continuation
// 往前的若干段组成;归档关系记在新账第一段(`ledger-restart`)与切回后的第一段(`ledger-resume`)上。

/// 一本账在盘上的几段
public struct LedgerBook: Sendable, Equatable {
    /// 最新一段的会话 id
    public let head: String
    /// 这本的各段(从新到旧,只看各段开头的接续行,不整段读)
    public let segmentIDs: [String]
}

/// 能切回的一本旧对话(/resume 的一条候选)
public struct ResumableConversation: Sendable, Equatable, Identifiable {
    /// 这本最新一段的会话 id(切回时交回它)
    public let id: String
    /// 最新一段的最后一行时刻
    public let lastAt: Date
    /// 第一句用户原话(没有为 nil)
    public let firstSaid: String?
    /// 用户的话与回复正文一共几条
    public let messageCount: Int

    public init(id: String, lastAt: Date, firstSaid: String?, messageCount: Int) {
        self.id = id
        self.lastAt = lastAt
        self.firstSaid = firstSaid
        self.messageCount = messageCount
    }
}

/// 切回用的一本旧账:整本读好的段、拼好的整本账(对话列表回填用)与候选摘要
struct ResumableBook: Sendable {
    let load: MainLedgerSegments
    let whole: Conversation
    let summary: ResumableConversation
}

/// 每本旧账的候选按(头一段,它的修改时间)记下:旧账不再写入,记下的一直有效(头一段变了就重读)。
/// 弹出 /resume 时只读新出现或变了的本
public final class ResumableCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (modified: Date, summary: ResumableConversation?)] = [:]

    public init() {}

    /// 记下的那份(内层 nil = 这本没有话、不列);没记过或头一段变了为 nil
    func entry(_ head: String, modified: Date) -> ResumableConversation?? {
        lock.withLock { entries[head].flatMap { $0.modified == modified ? .some($0.summary) : nil } }
    }

    func store(_ head: String, modified: Date, _ summary: ResumableConversation?) {
        lock.withLock { entries[head] = (modified, summary) }
    }
}

/// 后台读盘的取消记号:调用方被取消时置上,读盘那边每读一本之前看一眼
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

extension SessionJournal {
    /// 盘上找得到的各本账:第一本是当前这本(最新一段所在),其余是归档的,按发现先后(从近到远)。
    /// 切回过的旧账,当时的头成了新一本中间的一段——那样的「旧前缀」不单列(它的内容都在新的那本里)
    public func ledgerBooks(maxFiles: Int = 100_000) -> [LedgerBook] {
        guard let newest = newestAgentSegment() else { return [] }
        var books: [LedgerBook] = []
        var queue = [newest.parsed.id]
        var heads = Set<String>()
        var budget = maxFiles
        while !queue.isEmpty, budget > 0 {
            let head = queue.removeFirst()
            guard heads.insert(head).inserted else { continue }
            let (ids, archived) = scanBook(from: head, limit: budget)
            budget -= ids.count
            guard !ids.isEmpty else { continue }
            books.append(LedgerBook(head: head, segmentIDs: ids))
            queue += archived
        }
        let inner = Set(books.flatMap { $0.segmentIDs.dropFirst() })
        return books.enumerated().filter { $0.offset == 0 || !inner.contains($0.element.head) }.map(\.element)
    }

    /// 从头一段沿接续行往前列出这本的段,顺带收集途中记下的归档(重新开始、切回)。只读各段开头几行
    func scanBook(from head: String, limit: Int) -> (ids: [String], archived: [String]) {
        var ids: [String] = []
        var archived: [String] = []
        var next: String? = head
        let decoder = JSONDecoder()
        while let id = next, ids.count < limit, Self.isWellFormedID(id), !ids.contains(id), let text = Self.head(of: fileURL(for: id)) {
            ids.append(id)
            next = nil
            for line in text.split(separator: "\n").prefix(8) {
                guard let parsed = try? decoder.decode(JournalLine.self, from: Data(line.utf8)) else { continue }
                switch parsed.entry {
                case .continuation(let c): next = c.from
                case .ledgerRestart(let r): archived += [r.archived].compactMap { $0 }
                case .ledgerResume(let r):
                    archived += [r.archived].compactMap { $0 }
                    next = r.resumed
                default: break
                }
                if case .item = parsed.entry { break }
                if case .ledgerRecord = parsed.entry { break }
                if next != nil { break }
            }
        }
        return (ids, archived)
    }

    /// 能切回的旧对话:归档的各本里账上有话的,最近用过的在前。每本整本读一遍(取第一句与条数),调用方放后台;
    /// 给了 `cache` 就只读新出现或头一段变了的本。`isCancelled` 每读一本之前看一次,为真就停、交回 nil
    public func resumableConversations(cache: ResumableCache? = nil, maxFiles: Int = 100_000,
                                       isCancelled: () -> Bool = { false }) -> [ResumableConversation]? {
        var found: [ResumableConversation] = []
        for book in ledgerBooks(maxFiles: maxFiles).dropFirst() {
            guard !isCancelled() else { return nil }
            let modified = (try? FileManager.default.attributesOfItem(atPath: fileURL(for: book.head).path))?[.modificationDate] as? Date
            if let modified, let cached = cache?.entry(book.head, modified: modified) {
                if let cached { found.append(cached) }
                continue
            }
            let summary = resumableBook(book.head, maxFiles: maxFiles)?.summary
            if let modified { cache?.store(book.head, modified: modified, summary) }
            if let summary { found.append(summary) }
        }
        return found.sorted { $0.lastAt > $1.lastAt }
    }

    /// 读一遍这本旧账(整本):读好的段、拼好的整本账、候选摘要。账上没有话的为 nil(不列、不可切回)
    func resumableBook(_ head: String, maxFiles: Int = 100_000) -> ResumableBook? {
        guard let load = loadLedger(head: head, maxFiles: maxFiles, neededOnly: false) else { return nil }
        let whole = Self.rebuild(load.segments).conversation
        let items = whole.items
        let count = items.filter { Self.isMessage($0) }.count
        guard count > 0, let lastAt = load.newestLines.last?.timestamp else { return nil }
        return ResumableBook(load: load, whole: whole,
                             summary: ResumableConversation(id: head, lastAt: lastAt,
                                                            firstSaid: items.lazy.compactMap(Self.personSaid).first,
                                                            messageCount: count))
    }

    /// 切回那一段写好之后:把它接在读好的旧账段之后,按重启的读法拼账(不再读旧账);那一段读不出为 nil
    func restoreResumed(_ book: ResumableBook, resumeSegment id: String) -> RestoredLedger? {
        guard let lines = try? Self.readLines(fileURL(for: id)), let parsed = Self.parse(lines, id: id),
              parsed.resumesLedger, parsed.continues == book.summary.id else { return nil }
        return restoreLedger(from: MainLedgerSegments(newestLines: lines, segments: book.load.segments + [parsed],
                                                      olderHead: book.load.olderHead))
    }

    /// 对话列表上算一条的:用户的话(人说的)与带正文的回复
    static func isMessage(_ item: ConversationItem) -> Bool {
        switch item {
        case .user: personSaid(item) != nil
        case .assistant(let message): !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: false
        }
    }

    /// 人说的原话(语音或打字);事件、提示与说不出原话的为 nil
    static func personSaid(_ item: ConversationItem) -> String? {
        guard case .user(let text) = item else { return nil }
        if let said = ChatFeed.said(in: text) { return said }
        guard let label = EventInputLabel.parse(text), label.source.isPerson else { return nil }
        return ChatFeed.said(in: label.body)
    }

    /// 归档的旧账里还要用的段(ADR-0032,用户 2026-12-17 定):最新一段还在保留期内的那本,与当前这本同样保护
    /// (`protectedAgentSegments`);最新一段也过了保留期,整本照常按各段年龄清
    func protectedArchivedSegments(cutoff: Date) -> Set<String> {
        let fm = FileManager.default
        var kept = Set<String>()
        for book in ledgerBooks().dropFirst() {
            let modified = (try? fm.attributesOfItem(atPath: fileURL(for: book.head).path))?[.modificationDate] as? Date
            guard let modified, modified >= cutoff else { continue }
            kept.formUnion(protectedAgentSegments(cutoff: cutoff, load: loadLedger(head: book.head)))
        }
        return kept
    }
}
