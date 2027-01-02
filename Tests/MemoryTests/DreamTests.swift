import Foundation
import Testing
import TestTempRoot
@testable import Memory

/// 梦境改长期记忆的把关(ADR-0068 第 11 条):盯会编造、会丢记忆的
@Suite("梦境的把关", .timeLimit(.minutes(5)))
struct DreamTests {
    private func make(_ lines: [String]) throws -> LongTermMemory {
        let memory = LongTermMemory(directory: TestTempRoot.url.appendingPathComponent("dream-\(UUID().uuidString)"), now: { at() })
        try memory.update(note: { _ in "原来的" }) { draft in
            for line in lines { _ = try draft.add(line, to: .general) }
        }
        return memory
    }

    @Test("对得上用户原话的才加才改,行尾带那一天;对不上的不做,其余照做;改之前的样子退得回来")
    func grounded() throws {
        let memory = try make(["周报周五交", "办公室在三楼"])
        let outcome = try memory.dream([
            DreamChange(action: .add, file: "user", line: "回答用中文", said: 2),
            DreamChange(action: .add, file: "user", line: "喜欢喝茶"),
            DreamChange(action: .change, file: "memory", line: "周报周四交", old: "周报周五交", said: 9),
            DreamChange(action: .change, file: "memory", line: "办公室在五楼", old: "办公室在三楼", said: 1),
        ], said: [1, 2], day: "2026-12-11")
        #expect(outcome.counts == DreamCounts(added: 1, changed: 1))
        #expect(outcome.skipped.count == 2)
        let text = memory.render()
        #expect(text.contains("回答用中文(2026-12-11)") && text.contains("办公室在五楼(2026-12-11)") && text.contains("周报周五交"))
        #expect(!text.contains("喝茶") && !text.contains("周四") && !text.contains("三楼"))
        try memory.restore(try #require(memory.versions().first).id)
        #expect(memory.render().contains("三楼") && !memory.render().contains("回答用中文"))
    }

    @Test("一晚最多删两成:超出的不删;并掉的也算;并了一半认不准的整条不算")
    func removesAtMostAFifth() throws {
        let lines = (0..<30).map { "第 \($0) 号柜子放工具" }
        let memory = try make(lines)
        let merge = DreamChange(action: .merge, file: "memory", line: "第 20、21 号柜子放工具", olds: ["第 20 号柜子", "第 21 号柜子"])
        let broken = DreamChange(action: .merge, file: "memory", line: "第 22 号柜子", olds: ["第 22 号柜子", "第 23 号柜子", "没有这一行"])
        let outcome = try memory.dream((0..<10).map { DreamChange(action: .remove, file: "memory", old: "第 \($0) 号柜子") } + [merge, broken],
                                       said: [], day: "2026-12-11")
        #expect(outcome.counts.removed == 6)
        #expect(try memory.draft().entries(of: .general).count == 24)
        #expect(memory.render().contains("第 22 号柜子") && memory.render().contains("第 23 号柜子"))
    }

    @Test("主题页:新建与改写、退回时一起退(新建的拿掉);太长的、标题当不了文件名的不写,别的照写")
    func topicPages() throws {
        let memory = try make(["周报周五交"])
        let store = MemoryStore(directory: memory.directory)
        let first = try memory.dream([], pages: [TopicPage(title: "搬家", body: "在看房。"), TopicPage(title: "a/b", body: "x"),
                                                 TopicPage(title: "太长", body: String(repeating: "长", count: TopicPage.limit + 1))], said: [], day: "2026-12-10")
        #expect(first.pages == ["搬家"] && first.skippedPages.count == 2)
        let second = try memory.dream([DreamChange(action: .add, file: "user", line: "回答用中文", said: 1)],
                                      pages: [TopicPage(title: "搬家", body: "定了城西那套。"), TopicPage(title: "装修", body: "找了两家。")],
                                      said: [1], day: "2026-12-11")
        #expect(second.counts.text == "加 1 条、更新 2 个主题页")
        #expect(store.catalog().render().contains("搬家 2026-12-11 主题页:定了城西那套。"))
        #expect(try String(contentsOf: memory.topicIndex, encoding: .utf8).contains("[装修](<装修.md>):找了两家。"))

        try memory.restore(try #require(memory.versions().first).id)
        #expect(store.entry(id: "搬家")?.line == "在看房。" && store.entry(id: "装修") == nil)
        #expect(!memory.render().contains("回答用中文"))
        try memory.restore(try #require(memory.versions().first).id)
        #expect(store.entry(id: "装修") != nil && memory.render().contains("回答用中文"))
    }

    @Test("并页:留下的那页写成了才拿掉旧页,退得回;没写成的旧页不动")
    func mergedPages() throws {
        let memory = try make([])
        let store = MemoryStore(directory: memory.directory)
        _ = try memory.dream([], pages: [TopicPage(title: "搬家", body: "在看房。"), TopicPage(title: "看房", body: "城西两套。")],
                             said: [], day: "2026-12-10")
        let failed = try memory.dream([], pages: [TopicPage(title: "搬家", body: String(repeating: "长", count: TopicPage.limit + 1))],
                                      merging: ["搬家": ["看房"]], said: [], day: "2026-12-11")
        #expect(failed.absorbed.isEmpty && store.entry(id: "看房") != nil)
        let merged = try memory.dream([], pages: [TopicPage(title: "搬家", body: "在看城西两套。")],
                                      merging: ["搬家": ["看房"]], said: [], day: "2026-12-12")
        #expect(merged.absorbed == ["看房": "搬家"] && store.entry(id: "看房") == nil)
        try memory.restore(try #require(memory.versions().first).id)
        #expect(store.entry(id: "看房")?.line == "城西两套。")
    }

    @Test("主题页手改过:没了头部、没了空行的,正文一个字不少;模型把头部照抄回来的不留两份", arguments: [
        ("# 搬家\n更新:2026-12-10\n在看房。\n预算八千。", "在看房。\n预算八千。"),
        ("在看房。\n\n预算八千。", "在看房。\n\n预算八千。"),
        ("# 搬家\n更新:2026-12-10\n\n在看房。\n更新:2026-12-09\n", "在看房。\n更新:2026-12-09"),
    ])
    func handEditedPage(text: String, body: String) throws {
        let memory = try make([])
        let url = memory.topicIndex.deletingLastPathComponent().appendingPathComponent("搬家.md")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        let entry = try #require(MemoryStore(directory: memory.directory).entry(id: "搬家"))
        #expect(TopicPage(entry).body == body && entry.line == "在看房。")
        #expect(TopicPage.parse("<page title=\"搬家\">\n\(text)\n</page>") == [TopicPage(title: "搬家", body: body)])
    }

    @Test("回复里单独一条写坏了只丢那一条;没有两段的整份不认")
    func parsing() throws {
        let reply = try DreamReply(parsing: """
        <day>
        谈了 <b>记忆</b>。
        </day>
        <changes>
        [{"action":"add","file":"user","line":"回答用中文","said":1},{"action":"飞"},{"action":"remove","file":"memory","old":"旧的"}]
        </changes>
        """)
        #expect(reply.article == "谈了 <b>记忆</b>。")
        #expect(reply.changes.map(\.action) == [.add, .remove])
        #expect(throws: LongTermRejected.self) { try DreamReply(parsing: "我整理好了") }
    }
}
