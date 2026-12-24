import Foundation
import Testing
@testable import Memory

/// 结束后接着做的任务:档案一轮追加一节,旧节不动
@Suite("任务档案按轮", .timeLimit(.minutes(1)))
struct TaskArchiveRoundTests {
    private func round(_ number: Int, _ conclusion: String) -> TaskArchive {
        TaskArchive(taskID: "t-1", kind: "files", instruction: "扫下载文件夹", outcome: .completed, conclusion: conclusion,
                    endedAt: at(100), round: number)
    }

    private func text(_ store: MemoryStore) throws -> String {
        let directory = store.tasksDirectory
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        return try files.map { try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }.joined()
    }

    @Test("第二轮追加一节、第一节逐字不变;同一轮不重复写;第一轮不写轮次")
    func appendsPerRound() throws {
        let store = makeStore()
        _ = try store.archiveTask(round(1, "第一轮好了"))
        let first = try text(store)
        #expect(!first.contains("轮次"))
        #expect(try store.archiveTask(round(1, "又来")) == .alreadyArchived(id: "t-1"))
        #expect(try store.archiveTask(round(2, "第二轮好了")) == .written(id: "t-1"))
        #expect(try store.archiveTask(round(2, "重复")) == .alreadyArchived(id: "t-1"))
        let both = try text(store)
        #expect(both.hasPrefix(first))
        #expect(both.contains("第二轮好了") && both.contains("轮次") && !both.contains("重复"))
        #expect(store.completeTaskRounds() == ["t-1": 2])
    }
}
