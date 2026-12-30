import Foundation
import Testing
@testable import Memory

/// 任务档案末尾的用量一行(ADR-0026 第 3 节):有数据才出一行、位置在「原文」之后(档案末尾),
/// 没有它与改前的输出逐字相同;写读往返不丢;抹密钥时原样带过。存的是渲染好的展示串,Memory 不自己排版
@Suite("任务档案的用量一行", .timeLimit(.minutes(5)))
struct TaskArchiveUsageTests {
    /// 没有捎话、没有步骤的最小档案:输出短,方便逐字对
    private func archive(usage: String?) -> TaskArchive {
        TaskArchive(taskID: "t-1", kind: "desktop", instruction: "干个活", outcome: .completed,
                    startedAt: at(1), endedAt: at(61), journalID: "20261212-140317-000001", usage: usage)
    }

    /// 改前的输出(末尾是「原文」行);时刻用模块自己的写法,不随测试机的时区漂
    private var oldText: String {
        ["## t-1 · \(MemoryMarkdown.minute(at(61))) · desktop",
         "说明:干个活",
         "结果:完成",
         "开工:\(MemoryMarkdown.timestamp(at(1)))",
         "结束:\(MemoryMarkdown.timestamp(at(61)))",
         "用时:1 分 0 秒,0 步",
         "步骤:",
         "记入:\(MemoryMarkdown.timestamp(at(120)))",
         "原文:会话记录 20261212-140317-000001(留 30 天)"].joined(separator: "\n") + "\n"
    }

    @Test("没有用量:整行不出,输出与改前逐字相同")
    func renderWithoutUsageUnchanged() {
        #expect(MemoryMarkdown.render(archive(usage: nil), archivedAt: at(120)) == oldText)
    }

    @Test("有用量:末尾(「原文」之后)出一行「用量:…」")
    func renderAppendsUsageLine() {
        let text = MemoryMarkdown.render(archive(usage: "token 输入 28K(缓存 72%)· 输出 3K"), archivedAt: at(120))
        #expect(text == oldText + "用量:token 输入 28K(缓存 72%)· 输出 3K\n")
    }

    @Test("写读往返不丢;旧档案(没有这一行)读回为 nil,不算写一半")
    func roundTrip() throws {
        let store = makeStore()
        let withUsage = archive(usage: "token 输入 120(缓存 67%)· 输出 30")
        #expect(try store.archiveTask(withUsage) == .written(id: withUsage.taskID))
        #expect(try #require(store.taskArchive(taskID: withUsage.taskID)) == withUsage)
        // 旧档案:同一节没有「用量」行,读回 usage 为 nil、档案算写全(有「原文」一行)
        let url = store.tasksDirectory.appendingPathComponent("2026-12.md")
        try oldText.write(to: url, atomically: true, encoding: .utf8)
        let section = try #require(MemoryMarkdown.taskSections(try String(contentsOf: url, encoding: .utf8)).first)
        let parsed = try #require(MemoryMarkdown.parseTaskSection(section))
        #expect(parsed.archive.usage == nil && parsed.isComplete)
    }

    @Test("抹密钥时用量行原样带过(它只有数字与单位,写进去之前不用抹)")
    func redactionKeepsUsage() {
        let withUsage = archive(usage: "token 输入 28K· 输出 3K")
        #expect(withUsage.redacted().usage == "token 输入 28K· 输出 3K")
    }
}
