import Foundation
import Testing
@testable import Memory

/// 记忆目录与候选清单(ADR-0024 4.9 第 3、10 条)。
@Suite("MemoryCatalog", .timeLimit(.minutes(5)))
struct MemoryCatalogTests {
    private func entry(_ id: String, _ kind: MemoryKind, _ offset: TimeInterval, line: String = "一行", body: String = "正文") -> MemoryEntry {
        MemoryEntry(id: id, kind: kind, date: at(offset), line: line, body: body)
    }

    @Test("每条一行:编号、日期、类别、一行说明,不带正文;没有记忆时不带")
    func rendersOneLinePerEntry() {
        let catalog = MemoryCatalog([entry("t-1", .taskArchive, 0, line: "扫<下载>文件夹", body: "正文里的秘密细节")])
        let text = catalog.render()
        #expect(text == "<vela:memory>\nt-1 2026-12-12 任务:扫下载文件夹\n</vela:memory>")
        #expect(!text.contains("秘密细节"))
        #expect(MemoryCatalog([]).render() == "")
        #expect(MemoryCatalog.row(entry("t-<x>\ny", .taskArchive, 0)) == "t-x y 2026-12-12 任务:一行")
    }

    @Test("超过上限:笔记全在、检查点存档只剩最近一条,其余名额给最近的任务档案")
    func limitKeepsByKind() {
        var all: [MemoryEntry] = []
        for index in 0..<5 { all.append(entry("n-\(index)", .note, Double(index))) }
        for index in 0..<3 { all.append(entry("c-\(index)", .checkpointArchive, Double(100 + index))) }
        for index in 0..<10 { all.append(entry("t-\(index)", .taskArchive, Double(200 + index))) }
        all.sort { $0.date < $1.date }
        let catalog = MemoryCatalog(all, limit: 8)
        let ids = catalog.entries.map(\.id)
        #expect(ids == ["n-4", "n-3", "n-2", "n-1", "n-0", "c-2", "t-9", "t-8"])
        #expect(catalog.omittedCount == 10)
        #expect(catalog.render().contains("另有 10 条更早的没列出"))
        // 笔记比上限还多也全在
        #expect(MemoryCatalog(all, limit: 3).entries.filter { $0.kind == .note }.count == 5)
    }

    @Test("主题页多了只列最近更新的,任务档案还进得来;说明没列出几页")
    func pagesAreCapped() {
        let pages = (0..<MemoryCatalog.pageLimit + 5).map { entry("页\($0)", .page, Double($0)) }
        let catalog = MemoryCatalog(pages + [entry("t-1", .taskArchive, 1_000)])
        #expect(catalog.entries.filter { $0.kind == .page }.count == MemoryCatalog.pageLimit)
        #expect(!catalog.entries.contains { $0.id == "页4" } && catalog.entries.contains { $0.id == "页5" })
        #expect(catalog.entries.contains { $0.id == "t-1" } && catalog.omittedPages == 5)
        #expect(catalog.render().contains("其中 5 页是主题页"))
    }

    @Test("候选清单:范围内字面对得上的在前,对不上的也在、按新到旧;截到上限")
    func candidates() {
        let all = [
            entry("t-1", .taskArchive, 0, line: "扫下载文件夹", body: "安装包"),
            entry("t-2", .taskArchive, 10, line: "整理桌面", body: "截图"),
            entry("n-1", .note, 20, line: "以后叫我老高", body: "以后叫我老高"),
            entry("t-3", .taskArchive, 30, line: "清理下载", body: "删了 5 个安装包"),
            entry("t-old", .taskArchive, -86_400 * 40, line: "很久以前的下载", body: "下载"),
        ]
        let range = DateInterval(start: at(-3_600), end: at(3_600))
        let list = MemoryCandidates(all, query: "安装包", in: range)
        #expect(list.entries.map(\.id) == ["t-3", "t-1", "n-1", "t-2"])
        #expect(list.matchedCount == 2)
        #expect(list.totalInRange == 4)
        #expect(!list.isTruncated)
        // 字面上没有所问的词也挑得到(时间范围内)
        let synonym = MemoryCandidates(all, query: "清理下载的那次", in: range)
        #expect(synonym.matchedCount == 0)
        #expect(synonym.entries.map(\.id).contains("t-3"))
        let short = MemoryCandidates(all, query: nil, in: range, limit: 2)
        #expect(short.entries.map(\.id) == ["t-3", "n-1"])
        #expect(short.isTruncated)
    }

    @Test("存进去的记忆现画目录")
    func storeCatalog() throws {
        let store = makeStore(suffixes: ["0000e1"])
        try store.archiveTask(sampleArchive())
        try store.saveNote(MemoryNote(text: "记住:周五下午不开会", ledgerSeq: 1, inputID: nil, savedAt: at(200)))
        #expect(store.catalog().render() == """
        <vela:memory>
        n-0000e1 2026-12-12 笔记:记住:周五下午不开会
        t-8f3a00000000 2026-12-12 任务:扫下载文件夹,列出上个月的安装包和大小;
        </vela:memory>
        """)
    }
}
