import Foundation
import Testing
@testable import Memory
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 程序写的两类记忆(ADR-0024 4.9 第 1、2、9 条;第 6 节第 7 步验收):任务结束写档案、启动时补缺、检查点存档、
/// 写不进记警告不挡运行;请求尾部的记忆目录。
@Suite("MemoryArchiver")
struct MemoryArchiverTests {
    /// 整秒的时刻(档案读回到秒)
    private static let base: TimeInterval = 1_765_500_000

    private func event(_ seq: Int, _ type: String, _ subject: String, source: String, body: String = "{}") -> TaskBoardEvent {
        TaskBoardEvent(seq: seq, type: type, subject: subject, source: source, recordedAt: Self.base + Double(seq) * 7,
                       body: Data(body.utf8))
    }

    private func makeStore() -> MemoryStore {
        MemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("vela-archiver-\(UUID().uuidString)"))
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private func card(_ board: TaskLedger, _ taskID: String) throws -> TaskCard {
        try #require(board.card(taskID: taskID))
    }

    /// 任务档案文件的全文(测试里只写一个月)
    private func tasksText(_ store: MemoryStore) throws -> String {
        let folder = store.directory.appendingPathComponent("tasks")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first)
        return try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    /// 记下警告
    final class Warnings: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func add(_ text: String) { lock.withLock { seen.append(text) } }
        var all: [String] { lock.withLock { seen } }
    }

    /// 派一件、开工、走两步、完成
    private func runToCompletion(_ board: TaskLedger, _ taskID: String, from seq: Int) throws {
        try board.apply(event(seq, "task.desktop", taskID, source: "main", body: #"{"instruction":"扫下载文件夹,列出安装包"}"#))
        try board.apply(event(seq + 1, "task.progress", taskID, source: "desktop", body: #"{"phase":"start","journalID":"20261212-140310-a1b2c3"}"#))
        try board.apply(event(seq + 2, "task.progress", taskID, source: "desktop",
                              body: #"{"phase":"step","tool":"run_script","note":"列出了 7 个文件","callID":"c1"}"#))
        try board.apply(event(seq + 3, "task.progress", taskID, source: "desktop",
                              body: #"{"phase":"step","tool":"look","note":"看了一眼","callID":"c2"}"#))
        try board.apply(event(seq + 4, "task.completed", taskID, source: "desktop",
                              body: #"{"conclusion":"7 个安装包,共 2.1 GB","journalID":"20261212-140310-a1b2c3","noticesRead":1,"noticesUnread":0}"#))
    }

    @Test("任务一结束就写档案,读回的字段与看板上这张卡逐项一致;在跑的不写")
    func archivesWhenCardFinishes() async throws {
        let board = TaskLedger()
        let store = makeStore()
        let follow = MemoryArchiver(store: store).follow(board)
        defer { follow.cancel() }
        try board.apply(event(1, "task.desktop", "t-run", source: "main", body: #"{"instruction":"还在跑"}"#))
        try runToCompletion(board, "t-done", from: 10)
        #expect(await eventually { store.taskArchive(taskID: "t-done") != nil })
        let done = try card(board, "t-done")
        let read = try #require(store.taskArchive(taskID: "t-done"))
        #expect(read == MemoryArchiver.taskArchive(done))
        #expect(read.kind == "desktop" && read.instruction == done.instruction && read.outcome == .completed)
        #expect(read.conclusion == done.conclusion && read.journalID == done.journalID)
        #expect(read.steps == done.steps.map { TaskArchive.Step(tool: $0.tool, note: $0.note) })
        #expect(read.dispatchedAt == done.dispatchedAt.map(Date.init(timeIntervalSince1970:)))
        #expect(read.endedAt == done.endedAt.map(Date.init(timeIntervalSince1970:)))
        #expect(store.taskArchive(taskID: "t-run") == nil)
        #expect(MemoryArchiver.taskArchive(try card(board, "t-run")) == nil)
    }

    @Test("失败与已停止也写:原因换成人话进失败一栏")
    func archivesFailedAndStopped() throws {
        let board = TaskLedger()
        try board.apply(event(1, "task.desktop", "t-f", source: "main", body: #"{"instruction":"x"}"#))
        try board.apply(event(2, "task.failed", "t-f", source: "desktop", body: #"{"reason":"approvalDenied","detail":"执行命令?ls"}"#))
        try board.apply(event(3, "task.desktop", "t-s", source: "main", body: #"{"instruction":"y"}"#))
        try board.apply(event(4, "task.failed", "t-s", source: "desktop", body: #"{"reason":"stopped"}"#))
        let failed = try #require(MemoryArchiver.taskArchive(try card(board, "t-f")))
        #expect(failed.outcome == .failed && failed.failure == "放行被拒:执行命令?ls")
        let stopped = try #require(MemoryArchiver.taskArchive(try card(board, "t-s")))
        #expect(stopped.outcome == .stopped && stopped.failure == "已停止")
    }

    @Test("启动时(看板重放完)扫一遍已结束的卡补缺:已有的不重写,补发的「进程重启」失败卡也补上")
    func sweepsFinishedCardsOnStart() async throws {
        let board = TaskLedger()
        try runToCompletion(board, "t-old", from: 1)
        try board.apply(event(10, "task.desktop", "t-crash", source: "main", body: #"{"instruction":"做到一半"}"#))
        try board.apply(event(11, "task.progress", "t-crash", source: "desktop", body: #"{"phase":"start"}"#))
        try board.apply(event(12, "task.failed", "t-crash", source: "app", body: #"{"reason":"processRestart"}"#))
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        // t-old 上次已写过:扫的时候不重写
        #expect(archiver.archive(try card(board, "t-old")))
        let before = try tasksText(store)
        let follow = archiver.follow(board)
        defer { follow.cancel() }
        #expect(await eventually { store.taskArchive(taskID: "t-crash") != nil })
        #expect(store.taskArchive(taskID: "t-crash")?.failure == "进程重启,没做完")
        #expect(store.entries().filter { $0.id == "t-old" }.count == 1)
        let after = try tasksText(store)
        #expect(after.components(separatedBy: "## t-old").count == before.components(separatedBy: "## t-old").count)
    }

    @Test("写不进记忆:记警告、返回 false,不抛不挡")
    func writeFailureWarns() throws {
        // 记忆目录的位置被一个普通文件占着:建不了目录,怎么重试都写不进
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("vela-archiver-blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocker)
        let warnings = Warnings()
        let archiver = MemoryArchiver(store: MemoryStore(directory: blocker), warn: { warnings.add($0) })
        let board = TaskLedger()
        try runToCompletion(board, "t-1", from: 1)
        #expect(!archiver.archive(try card(board, "t-1")))
        #expect(!archiver.saveCheckpoint(CheckpointRecord(journalID: "j", ledgerSeq: 3, text: "检查点", recordedAt: Date())))
        #expect(warnings.all.count == 2)
        #expect(warnings.all[0].contains("t-1"))
        #expect(warnings.all[1].contains("#3"))
    }

    @Test("检查点入账的记录存成一份存档,出处是段 id + 账序号,同一出处只存一份")
    func savesCheckpoint() throws {
        let store = makeStore()
        let archiver = MemoryArchiver(store: store)
        let record = CheckpointRecord(journalID: "20261212-140310-a1b2c3", ledgerSeq: 42, text: "## 6. 当前工作\n正在清理。",
                                      recordedAt: Date(timeIntervalSince1970: Self.base))
        #expect(archiver.saveCheckpoint(record))
        #expect(archiver.saveCheckpoint(record))
        #expect(store.hasCheckpoint(journalID: "20261212-140310-a1b2c3", ledgerSeq: 42))
        #expect(store.entries().filter { $0.kind == .checkpointArchive }.count == 1)
    }

    @Test("请求尾部的记忆目录:每条一行、不带正文;没有记忆时不带")
    func catalogContext() async throws {
        let store = makeStore()
        let context = MemoryCatalogContext(store: store)
        #expect(await context.render() == "")
        let board = TaskLedger()
        try runToCompletion(board, "t-1", from: 1)
        MemoryArchiver(store: store).archive(try card(board, "t-1"))
        let rendered = await context.render()
        let lines = rendered.split(separator: "\n").map(String.init)
        #expect(lines.first == "<vela:memory>" && lines.last == "</vela:memory>")
        #expect(lines.count == 3)
        #expect(lines[1].hasPrefix("t-1 ") && lines[1].contains("任务:扫下载文件夹"))
        #expect(!rendered.contains("7 个安装包"))  // 结论在正文里,目录不带
    }
}
