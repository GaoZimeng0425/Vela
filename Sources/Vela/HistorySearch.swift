import Foundation
import Memory
import Session

/// 翻记录的全文检索编排(ADR-0053 决定 4):查询前先对账,没有后台任务、不挂钩子。
/// 记忆四个目录的文件与各场会话的 JSONL 按(路径、修改时间、大小)记账:变了的重建那一份、消失的删行、其余沿用;
/// 这会儿读不出的源不记账,下次搜索再试;对账逐源之间看取消(Esc 就停,已做完的源照常落账)。
/// 取料出口先过抹除器——会话一路过 `AgentSessions.redacted`(活会话的 `events(of:)` 回的是内存原文,抹除只在
/// 落盘那一处),记忆一路过 `SecretRedactor.redact`(盘上已抹,恒等)——内存里的原文因此不会进索引库。
/// 索引库文件随时可删:每次查询前看主文件还在不在,不在就把 `-wal`/`-shm` 一并清掉重开一个,下次对账按空库整份重建。
final class HistorySearch: @unchecked Sendable {
    /// 库文件还在不在的检查与重开都在一把锁里
    private let lock = NSLock()
    private var index: SearchIndex?
    /// 建库的地址;查询时现开,失败下次再试
    private let url: URL
    let store: MemoryStore
    /// nil = 只有记忆(测试或没接会话记录)
    let sessions: AgentSessions?

    /// 现用的库文件地址(测试看)
    var indexURL: URL? { lock.withLock { index?.url } }

    init(url: URL, store: MemoryStore, sessions: AgentSessions?) {
        self.url = url
        self.store = store
        self.sessions = sessions
    }

    /// 手上的库:主文件被删了(用户清的)就重开一个;建不出来给 nil,按词搜当场答没接上。
    /// 重开前把伴生 -wal/-shm 一并删:只删主文件时旧的伴生可能被回放,复活已删的行
    private func current() -> SearchIndex? {
        lock.lock()
        defer { lock.unlock() }
        if let index, FileManager.default.fileExists(atPath: url.path) { return index }
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix)) }
        let reopened = try? SearchIndex(url: url)
        index = reopened
        return reopened
    }

    /// 先对账再按词搜;`kind` 只搜一类(nil = 全部),时间范围过滤在日期列上做
    func search(_ query: String, kind: String? = nil, in range: DateInterval, limit: Int = 40) async -> [SearchHit] {
        guard let index = current() else { return [] }
        await reconcile(with: index)
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return (try? index.search(terms: terms, kinds: kind.map { Set([$0]) } ?? [], between: range.start,
                                  and: range.end, limit: limit)) ?? []
    }

    /// 盘上的记忆文件与会话文件,对齐到索引(枚举被取消就停,已枚举的不用管:对账以传入的整份名单为准)
    private func reconcile(with index: SearchIndex) async {
        let fileManager = FileManager.default
        var sources: [SearchSource] = []
        for file in store.entriesByFile() {
            if Task.isCancelled { return }
            if let (modified, size) = Self.state(of: file.url, fileManager) {
                sources.append(SearchSource(key: Self.memoryPrefix + file.url.path, modified: modified, size: size))
            }
        }
        if let directory = sessions?.directory, let names = try? fileManager.contentsOfDirectory(atPath: directory.path) {
            for name in names where name.hasSuffix(".jsonl") {
                if Task.isCancelled { return }
                let url = directory.appendingPathComponent(name)
                if let (modified, size) = Self.state(of: url, fileManager) {
                    sources.append(SearchSource(key: Self.sessionPrefix + url.deletingPathExtension().lastPathComponent,
                                                modified: modified, size: size))
                }
            }
        }
        _ = try? await index.reconcile(sources) { [store, sessions] key in
            await Self.rebuild(key, store: store, sessions: sessions)
        }
    }

    /// 记忆源的键前缀与会话源的键前缀(对账表的 key)
    static let memoryPrefix = "memory:"
    static let sessionPrefix = "session:"

    /// 盘上文件的(修改时间、大小);读不出为 nil(不记账,下次再试)
    private static func state(of url: URL, _ fileManager: FileManager) -> (Double, Int)? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970,
              let size = (attributes[.size] as? NSNumber)?.intValue else { return nil }
        return (modified, size)
    }

    /// 一份源的重建:记忆按文件给条目;会话逐条取「用户的话 / 回复正文 / 工具名:结果」(大文件逐条取料)。
    /// 这会儿读不出给 nil(不记账,下次搜索再试);没料给空(记上账)。
    /// 出库前再抹一遍:会话一路已在 `searchableEntries` 里过 `redacted`,记忆一路在这里过 `SecretRedactor.redact`
    /// (盘上的 Markdown 已抹,恒等)——口径一致,内存原文进不了库
    private static func rebuild(_ key: String, store: MemoryStore, sessions: AgentSessions?) async -> [SearchDocument]? {
        if key.hasPrefix(memoryPrefix) {
            let path = String(key.dropFirst(memoryPrefix.count))
            guard let file = store.entriesByFile().first(where: { $0.url.path == path }) else {
                // 枚举时在、重建时没了:盘上已没有这份料,记空
                return FileManager.default.fileExists(atPath: path) ? nil : []
            }
            guard (try? String(contentsOf: file.url, encoding: .utf8)) != nil else { return nil }
            return file.entries.map { entry in
                SearchDocument(kind: Self.indexKind(entry.kind), sourceID: entry.id, day: entry.date,
                               title: SecretRedactor.redact(entry.line), body: SecretRedactor.redact(entry.body),
                               raw: SecretRedactor.redact(entry.body))
            }
        }
        guard key.hasPrefix(sessionPrefix) else { return [] }
        let id = String(key.dropFirst(sessionPrefix.count))
        guard let sessions else { return [] }
        // 翻记录自己的结果不进索引,免得越翻越多(与旧的逐场查账同一规矩)
        guard let entries = await sessions.searchableEntries(of: id, skippingTools: [MainAgentToolName.searchHistory]) else {
            return nil
        }
        return entries.map {
            SearchDocument(kind: SearchKind.ledger, sourceID: "\(id):\($0.seq)", day: $0.at, title: "", body: $0.text, raw: $0.text)
        }
    }

    /// 记忆类别 → 索引类别
    private static func indexKind(_ kind: MemoryKind) -> String {
        switch kind {
        case .taskArchive: SearchKind.task
        case .checkpointArchive: SearchKind.checkpoint
        case .note: SearchKind.note
        case .day: SearchKind.day
        case .page: SearchKind.page
        }
    }

    /// 索引类别 → 中文(结果行用)
    static func label(ofKind kind: String) -> String? {
        switch kind {
        case SearchKind.task: "任务"
        case SearchKind.checkpoint: "检查点"
        case SearchKind.note: "笔记"
        case SearchKind.day: "每天一篇"
        case SearchKind.page: "主题页"
        default: nil
        }
    }
}
