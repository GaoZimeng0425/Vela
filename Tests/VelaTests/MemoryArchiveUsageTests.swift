import Foundation
import Testing
import AgentCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 程序写的任务档案末尾记一行总用量(ADR-0026 第 3 节):两处建档案的地方各传各的——
/// 主路径取看板卡上的用量,对账路径取会话记录收尾行记的;口径与任务卡一致,有数据才记
@Suite("任务档案的用量来源", .timeLimit(.minutes(1)))
struct MemoryArchiveUsageTests {
    private let usage = TokenUsage(input: 28_000, output: 3_000, cachedInput: 20_160, total: 31_000)

    @Test("看板的卡建档案:用量按任务卡的写法记;没报(旧任务、接口没回)不记;没结束的卡不建档案")
    func cardCarriesUsage() {
        var card = TaskCard(taskID: "t-1", kind: "desktop", instruction: "干", column: .completed, dispatchedAt: nil)
        card.usage = TaskTokenUsage(input: 28_000, output: 3_000, cachedInput: 20_160, total: 31_000)
        #expect(MemoryArchiver.taskArchive(card)?.usage == "token 输入 28K(缓存 72%)· 输出 3K")
        card.usage = nil
        #expect(MemoryArchiver.taskArchive(card)?.usage == nil)
        card.column = .running
        #expect(MemoryArchiver.taskArchive(card) == nil)
    }

    @Test("对账从会话记录补档案:用量取收尾行记的;没收尾行或收尾行没带就不记")
    func runCarriesUsage() {
        let end = JournalEntry.TaskRunEnd(result: "completed", conclusion: "好", noticesRead: 0, unreadNotices: [], usage: usage)
        let run = ArchiveSources.TaskRun(journalID: "20261212-140317-000001", taskID: "t-2", kind: "desktop",
                                         instruction: "干", steps: [], startedAt: Date(timeIntervalSince1970: 0),
                                         endedAt: Date(timeIntervalSince1970: 60), end: end)
        #expect(MemoryArchiver.taskArchive(run).usage == "token 输入 28K(缓存 72%)· 输出 3K")
        let bare = JournalEntry.TaskRunEnd(result: "completed", conclusion: "好", noticesRead: 0, unreadNotices: [])
        #expect(MemoryArchiver.taskArchive(runWithEnd(bare, from: run)).usage == nil)
        #expect(MemoryArchiver.taskArchive(runWithEnd(nil, from: run)).usage == nil)
    }

    /// 换一份收尾(或去掉收尾)
    private func runWithEnd(_ end: JournalEntry.TaskRunEnd?, from run: ArchiveSources.TaskRun) -> ArchiveSources.TaskRun {
        ArchiveSources.TaskRun(journalID: run.journalID, taskID: run.taskID, kind: run.kind, instruction: run.instruction,
                               steps: run.steps, startedAt: run.startedAt, endedAt: run.endedAt, end: end)
    }
}
