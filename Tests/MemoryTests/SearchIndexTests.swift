import Foundation
import Testing
import TestTempRoot
@testable import Memory

/// 全文检索索引:查询(短语、或、bm25、类别与时间过滤)与查询前对账(ADR-0053 决定 1、3、4)。
@Suite("SearchIndex", .timeLimit(.minutes(5)))
struct SearchIndexTests {
    /// 临时文件库(跑完整个 TestTempRoot 会收走)
    private func fileURL(_ name: String) -> URL {
        TestTempRoot.url.appendingPathComponent("search-index-\(name)-\(UUID().uuidString).sqlite")
    }

    private func document(_ body: String, kind: String = SearchKind.note, day: TimeInterval = 0) -> SearchDocument {
        SearchDocument(kind: kind, sourceID: "src", day: Date(timeIntervalSince1970: day), title: "一行", body: body, raw: body)
    }

    /// 记下 rebuild 对每个源调了几次
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func hit(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
        func count(_ key: String) -> Int { lock.withLock { counts[key] ?? 0 } }
    }

    // MARK: - 查询

    @Test("查「周报」命中含它的三条,不含的不出;bm25 排,两个词都命中的排第一")
    func queryRanksAndFilters() async throws {
        let index = try SearchIndex()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        try await index.reconcile([
            SearchSource(key: "a", modified: 1, size: 1),
            SearchSource(key: "b", modified: 1, size: 1),
            SearchSource(key: "c", modified: 1, size: 1),
        ]) { key in
            switch key {
            case "a": [self.document("老王让我把周报发到群里", day: base.timeIntervalSince1970)]
            case "b": [self.document("周报初稿写好了,老王看过", day: base.timeIntervalSince1970 + 10)]
            case "c": [self.document("周报还没写", day: base.timeIntervalSince1970 + 20)]
            default: []
            }
        }
        let hits = try index.search(terms: ["周报"], between: .distantPast, and: .distantFuture)
        #expect(hits.count == 3)
        // 「老王 周报」:两个词都命中的两条在前
        let both = try index.search(terms: ["老王", "周报"], between: .distantPast, and: .distantFuture)
        #expect(both.count == 3)
        #expect(Set(both.prefix(2).map(\.raw)) == ["老王让我把周报发到群里", "周报初稿写好了,老王看过"])
    }

    @Test("kind 过滤与时间范围过滤都在普通列上做;没有命中如实给空")
    func kindAndRangeFilters() async throws {
        let index = try SearchIndex()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        try await index.reconcile([SearchSource(key: "a", modified: 1, size: 1)]) { _ in
            [self.document("清理桌面", kind: SearchKind.note, day: base.timeIntervalSince1970),
             self.document("清理下载", kind: SearchKind.ledger, day: base.timeIntervalSince1970 + 86_400),
             self.document("清理图片", kind: SearchKind.note, day: base.timeIntervalSince1970 - 86_400)]
        }
        let notes = try index.search(terms: ["清理"], kinds: [SearchKind.note], between: .distantPast, and: .distantFuture)
        #expect(notes.map(\.kind) == [SearchKind.note, SearchKind.note])
        let ranged = try index.search(terms: ["清理"], between: base.addingTimeInterval(-3600), and: base.addingTimeInterval(3600))
        #expect(ranged.map(\.raw) == ["清理桌面"])
        let missing = try index.search(terms: ["不存在的词"], between: .distantPast, and: .distantFuture)
        #expect(missing.isEmpty)
        // 词切不出东西(纯标点)也如实给空
        let punctuation = try index.search(terms: ["。。。"], between: .distantPast, and: .distantFuture)
        #expect(punctuation.isEmpty)
    }

    // MARK: - 对账

    @Test("对账:第一次建全;变了的只重建那一份;消失的删行;其余沿用")
    func reconcileBuildsAndRebuildsOnlyChanged() async throws {
        let index = try SearchIndex()
        let counter = Counter()
        let documents: @Sendable (String) async -> [SearchDocument]? = { key in
            counter.hit(key)
            return key == "a" ? [self.document("甲的周报")] : [self.document("乙的周报")]
        }
        try await index.reconcile([SearchSource(key: "a", modified: 1, size: 10), SearchSource(key: "b", modified: 2, size: 20)],
                                  rebuild: documents)
        #expect(counter.count("a") == 1 && counter.count("b") == 1)
        #expect(try index.search(terms: ["周报"], between: .distantPast, and: .distantFuture).count == 2)

        // a 变了(修改时间、大小),b 没动:只重建 a,b 沿用
        try await index.reconcile([SearchSource(key: "a", modified: 9, size: 30), SearchSource(key: "b", modified: 2, size: 20)],
                                  rebuild: documents)
        #expect(counter.count("a") == 2 && counter.count("b") == 1)
        #expect(try index.search(terms: ["周报"], between: .distantPast, and: .distantFuture).count == 2)

        // b 消失:它的行删掉
        try await index.reconcile([SearchSource(key: "a", modified: 9, size: 30)], rebuild: documents)
        #expect(counter.count("b") == 1)
        let remaining = try index.search(terms: ["周报"], between: .distantPast, and: .distantFuture)
        #expect(remaining.map(\.raw) == ["甲的周报"])
    }

    @Test("重建给的料整份替换:改文件后再搜是新内容,旧行不在")
    func rebuildReplacesRows() async throws {
        let index = try SearchIndex()
        try await index.reconcile([SearchSource(key: "a", modified: 1, size: 15)]) { (_: String) -> [SearchDocument]? in
            [self.document("旧的一段话")]
        }
        try await index.reconcile([SearchSource(key: "a", modified: 2, size: 18)]) { (_: String) -> [SearchDocument]? in
            [self.document("新的一段周报")]
        }
        let hits = try index.search(terms: ["周报"], between: .distantPast, and: .distantFuture)
        #expect(hits.map(\.raw) == ["新的一段周报"])
        #expect(try index.search(terms: ["旧的"], between: .distantPast, and: .distantFuture).isEmpty)
    }

    @Test("删掉索引文件:下一次对账当空库,把所有源重建出来")
    func deletedFileRebuildsFromScratch() async throws {
        let url = fileURL("rebuild")
        let counter = Counter()
        func build() throws -> SearchIndex {
            try SearchIndex(url: url)
        }
        let sources = [SearchSource(key: "a", modified: 1, size: 10)]
        do {
            let first = try build()
            try await first.reconcile(sources) { key in
                counter.hit(key)
                return [self.document("甲的周报")]
            }
        }
        #expect(counter.count("a") == 1)
        // 文件删掉(连 WAL 一起),重开一个:记账没了,整份重建
        try FileManager.default.removeItem(at: url)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix)) }
        let second = try build()
        try await second.reconcile(sources) { key in
            counter.hit(key)
            return [self.document("甲的周报")]
        }
        #expect(counter.count("a") == 2)
        #expect(try second.search(terms: ["周报"], between: .distantPast, and: .distantFuture).count == 1)
        // 同一个库句柄对账没变化的不重建
        try await second.reconcile(sources) { key in
            counter.hit(key)
            return []
        }
        #expect(counter.count("a") == 2)
    }

    @Test("抹密钥:料里像密钥的串照原样进索引由调用方负责;这里验证的是索引存的就是给的料(不加工)")
    func storesRawVerbatim() async throws {
        let index = try SearchIndex()
        let secret = "password: Hunter22abc 别忘了"
        try await index.reconcile([SearchSource(key: "a", modified: 1, size: 1)]) { _ in
            [self.document("占位符 密钥 \(SecretRedactor.placeholder)")]
        }
        let hits = try index.search(terms: ["占位符"], between: .distantPast, and: .distantFuture)
        #expect(hits.map(\.raw) == ["占位符 密钥 \(SecretRedactor.placeholder)"])
        #expect(!hits[0].raw.contains("Hunter22abc") && !hits[0].raw.contains(secret))
    }

    @Test("rebuild 给 nil 的源不记账:再对账时重新尝试,旧行沿用")
    func unreadableSourceNotRecorded() async throws {
        let url = fileURL("unreadable")
        let index = try SearchIndex(url: url)
        // a 读不出(不记账),b 正常;再对账时 a 恢复了(mtime 变)→ 重建出来
        try await index.reconcile([SearchSource(key: "a", modified: 1, size: 1), SearchSource(key: "b", modified: 1, size: 1)]) { key in
            key == "a" ? nil : [self.document("乙的周报")]
        }
        #expect(try index.search(terms: ["周报"], between: .distantPast, and: .distantFuture).map(\.raw) == ["乙的周报"])
        try await index.reconcile([SearchSource(key: "a", modified: 2, size: 2), SearchSource(key: "b", modified: 1, size: 1)]) { key in
            key == "a" ? [self.document("甲的周报")] : [self.document("乙的周报")]
        }
        #expect(try index.search(terms: ["周报"], between: .distantPast, and: .distantFuture).count == 2)
    }

    @Test("对账响应取消:取消就停,下一源不开始,已做完的照常落账")
    func reconcileStopsWhenCancelled() async throws {
        let index = try SearchIndex()
        let counter = Counter()
        let sources = [SearchSource(key: "a", modified: 1, size: 1), SearchSource(key: "b", modified: 1, size: 1)]
        let task = Task {
            try await index.reconcile(sources) { key in
                counter.hit(key)
                if key == "a" { try? await Task.sleep(nanoseconds: 50_000_000) } // 给测试一个确定的取消窗口
                return [self.document("甲的周报")]
            }
        }
        // 等第一源建完(上限 60 秒)再取消:第二源不开始(a 正在处理中的落账可能被取消打断,不再往 b 走)
        for _ in 0..<6000 where counter.count("a") == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        task.cancel()
        _ = try? await task.value
        #expect(counter.count("a") == 1 && counter.count("b") == 0)
    }

    @Test("索引库文件 0600:主文件与伴生 -wal/-shm 都收紧(与记忆、会话记录同一口径)")
    func indexFilesAreOwnerOnly() async throws {
        let url = fileURL("perms")
        let index = try SearchIndex(url: url)
        let permissions: (String) -> Int? = { path in
            ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue
        }
        #expect(permissions(url.path) == 0o600)
        try await index.reconcile([SearchSource(key: "a", modified: 1, size: 1)]) { (_: String) -> [SearchDocument]? in
            [self.document("甲的周报")]
        }
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            #expect(permissions(url.path + suffix) == 0o600)
        }
    }
}
