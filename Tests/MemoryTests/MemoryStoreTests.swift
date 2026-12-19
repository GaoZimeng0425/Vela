import Foundation
import Testing
@testable import Memory

/// 记忆的存放(ADR-0024 4.9 第 1、2、4、13 条):三类的写法、读回、查重、删笔记、抹密钥。
@Suite("MemoryStore", .timeLimit(.minutes(1)))
struct MemoryStoreTests {
    @Test("任务档案按月追加,读回的字段与写下的一致(时刻到秒)")
    func taskArchiveRoundTrip() throws {
        let store = makeStore()
        let archive = sampleArchive()
        #expect(try store.archiveTask(archive) == .written(id: archive.taskID))
        #expect(try store.archiveTask(sampleArchive("t-000000000002", day: 13)) == .written(id: "t-000000000002"))
        let read = try #require(store.taskArchive(taskID: archive.taskID))
        #expect(read == archive)
        let file = store.tasksDirectory.appendingPathComponent("2026-12.md")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasPrefix("## t-8f3a00000000 · 2026-12-12 14:04 · files\n说明:扫下载文件夹"))
        #expect(text.contains("用时:1 分 39 秒,2 步"))
        #expect(text.contains("原文:会话记录 20261212-140310-a1b2c3(留 30 天)"))
        #expect(store.entries().map(\.id) == ["t-8f3a00000000", "t-000000000002"])
    }

    @Test("同一任务号只写一次")
    func taskArchiveIdempotent() throws {
        let store = makeStore()
        try store.archiveTask(sampleArchive())
        #expect(try store.archiveTask(sampleArchive()) == .alreadyArchived(id: "t-8f3a00000000"))
        #expect(store.entries().count == 1)
    }

    @Test("说明与结论里的换行、行首的 ## 不会把档案切错;失败、停止、进程中断各自读得回")
    func taskArchiveMultiline() throws {
        let store = makeStore()
        let tricky = TaskArchive(taskID: "t-000000000003", kind: nil, instruction: "第一行\n## 假标题\n- 假步骤",
                                 outcome: .failed, failure: "出错:网络\n断了", dispatchedAt: at(), endedAt: at(5))
        let stopped = TaskArchive(taskID: "t-000000000004", kind: "desktop", instruction: "停我", outcome: .stopped,
                                  failure: "已停止", endedAt: at(6))
        let crashed = TaskArchive(taskID: "t-000000000005", kind: "desktop", instruction: "崩了", outcome: .interrupted,
                                  startedAt: at(7), journalID: "20261212-140317-000001")
        for archive in [tricky, stopped, crashed] { try store.archiveTask(archive) }
        #expect(store.taskArchive(taskID: tricky.taskID) == tricky)
        #expect(store.taskArchive(taskID: stopped.taskID) == stopped)
        #expect(store.taskArchive(taskID: crashed.taskID) == crashed)
        #expect(store.entries().count == 3)
    }

    @Test("检查点一条一个文件,按出处查重;一行说明是「当前工作」头一句(日期由目录那一行带出)")
    func checkpoint() throws {
        let store = makeStore(suffixes: ["00000a", "00000b"])
        let archive = CheckpointArchive(text: sampleCheckpoint, journalID: "20261212-140310-a1b2c3", ledgerSeq: 42, recordedAt: at())
        #expect(try store.saveCheckpoint(archive) == .written(id: "c-00000a"))
        #expect(try store.saveCheckpoint(archive) == .alreadyArchived(id: "c-00000a"))
        #expect(store.hasCheckpoint(journalID: "20261212-140310-a1b2c3", ledgerSeq: 42))
        #expect(!store.hasCheckpoint(journalID: "20261212-140310-a1b2c3", ledgerSeq: 43))
        let entry = try #require(store.entry(id: "c-00000a"))
        #expect(entry.kind == .checkpointArchive)
        #expect(entry.line == "正在清理安装包。")
        #expect(entry.body.contains(sampleCheckpoint))
        #expect(entry.body.contains("出处:会话记录 20261212-140310-a1b2c3 #42"))
    }

    @Test("笔记照存原话与出处;删了就没了;只删笔记,编号写法不对的不碰")
    func notes() throws {
        let store = makeStore(suffixes: ["0000a1"])
        let id = try store.saveNote(MemoryNote(text: "以后叫我老高。别用敬称", ledgerSeq: 12, inputID: "event:120", savedAt: at()))
        #expect(id == "n-0000a1")
        let entry = try #require(store.entry(id: id))
        #expect(entry.line == "以后叫我老高。")
        #expect(entry.body.hasSuffix("\n\n以后叫我老高。别用敬称"))
        #expect(entry.body.contains("出处:会话记录 #12(输入 event:120)"))
        #expect(try store.deleteNote(id: "../tasks/2026-12") == false)
        #expect(try store.deleteNote(id: "c-0000a1") == false)
        #expect(try store.deleteNote(id: id))
        #expect(store.entry(id: id) == nil)
        #expect(try store.deleteNote(id: id) == false)
    }

    @Test("三类都抹密钥,其余逐字照存;一行说明取自抹过的文本")
    func redactsAllKinds() throws {
        let store = makeStore(suffixes: ["0000c1", "0000d1"])
        let key = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv"
        let mark = SecretRedactor.placeholder
        try store.archiveTask(sampleArchive(instruction: "用 \(key) 调接口;只列不删"))
        try store.saveCheckpoint(CheckpointArchive(text: sampleCheckpoint + "\n令牌:\(key)", journalID: nil, ledgerSeq: 1, recordedAt: at()))
        try store.saveNote(MemoryNote(text: "我的 key 是 \(key)。记住", ledgerSeq: 3, inputID: nil, savedAt: at()))
        let entries = store.entries()
        #expect(entries.count == 3)
        for entry in entries {
            #expect(!entry.body.contains(key))
            #expect(!entry.line.contains(key))
        }
        #expect(store.taskArchive(taskID: "t-8f3a00000000")?.instruction == "用 \(mark) 调接口;只列不删")
        #expect(store.entry(id: "n-0000d1")?.line == "我的 key 是 \(mark)。")
        #expect(store.entry(id: "c-0000c1")?.body.hasSuffix("令牌:\(mark)") == true)
    }

    @Test("用户手改了文件,下次读就是新的;坏节跳过不影响别的")
    func readsManualEdits() throws {
        let store = makeStore()
        try store.archiveTask(sampleArchive())
        let file = store.tasksDirectory.appendingPathComponent("2026-12.md")
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "扫下载文件夹", with: "扫桌面") + "\n## 坏的标题\n乱写一通\n"
        try text.write(to: file, atomically: false, encoding: .utf8)
        #expect(store.entries().count == 1)
        #expect(store.taskArchive(taskID: "t-8f3a00000000")?.instruction.hasPrefix("扫桌面") == true)
    }

    @Test("目录与文件权限:0700 / 0600")
    func permissions() throws {
        let store = makeStore()
        try store.saveNote(MemoryNote(text: "记住", ledgerSeq: nil, inputID: nil, savedAt: at()))
        let fm = FileManager.default
        let dirMode = try fm.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int
        let files = try fm.contentsOfDirectory(atPath: store.notesDirectory.path)
        let fileMode = try fm.attributesOfItem(atPath: store.notesDirectory.appendingPathComponent(files[0]).path)[.posixPermissions] as? Int
        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)
    }

    @Test("外来的类型名伪造不出节标题;任务号写法不对拒写")
    func headerCannotBeForged() throws {
        let store = makeStore()
        let forged = TaskArchive(taskID: "t-000000000006", kind: "files · x\n## t-evil · 2026-12-12 14:03 · y",
                                 instruction: "正常\r\n## t-evil2 · 2026-12-12 14:03 · z",
                                 outcome: .completed, endedAt: at())
        try store.archiveTask(forged)
        #expect(store.entries().map(\.id) == ["t-000000000006"])
        #expect(store.taskArchive(taskID: "t-000000000006")?.kind == "files  x ## t-evil  2026-12-12 14:03  y")
        #expect(throws: MemoryWriteFailed.self) {
            try store.archiveTask(TaskArchive(taskID: "t-1 · 2026\n## t-2", kind: nil, instruction: "x", outcome: .completed, endedAt: at()))
        }
        #expect(store.entries().count == 1)
    }

    @Test("三个时刻都没有:用写下的时刻定日期,读得回、查重有效")
    func archiveWithoutTimes() throws {
        let store = MemoryStore(directory: makeStore().directory, now: { at(3_600) })
        let bare = TaskArchive(taskID: "t-000000000007", kind: nil, instruction: TaskArchiveFixtures.unreadable, outcome: .failed,
                               failure: "进程重启,没做完")
        #expect(try store.archiveTask(bare) == .written(id: bare.taskID))
        #expect(try store.archiveTask(bare) == .alreadyArchived(id: bare.taskID))
        let entries = store.entries()
        #expect(entries.map(\.id) == [bare.taskID])
        #expect(entries.first?.date == at(3_600))
        #expect(store.taskArchive(taskID: bare.taskID) == bare)
        let text = try String(contentsOf: store.tasksDirectory.appendingPathComponent("2026-12.md"), encoding: .utf8)
        #expect(text.components(separatedBy: "## t-000000000007").count == 2)
    }

    @Test("CRLF 换行、编辑器去掉行尾空白之后照样读全;查重与删除有效")
    func toleratesEditorRewrites() throws {
        let store = makeStore(suffixes: ["0000f1"])
        let archive = TaskArchive(taskID: "t-000000000008", kind: "files", instruction: "第一段\n\n第二段", outcome: .completed,
                                  conclusion: "好了", endedAt: at())
        try store.archiveTask(archive)
        let id = try store.saveNote(MemoryNote(text: "记住这件事", ledgerSeq: 2, inputID: nil, savedAt: at()))
        let taskFile = store.tasksDirectory.appendingPathComponent("2026-12.md")
        let noteFile = store.notesDirectory.appendingPathComponent(id + ".md")
        for url in [taskFile, noteFile] {
            let text = try String(contentsOf: url, encoding: .utf8)
            let rewritten = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
                .joined(separator: "\r\n")
            try rewritten.write(to: url, atomically: false, encoding: .utf8)
        }
        #expect(store.taskArchive(taskID: archive.taskID) == archive)
        #expect(try store.archiveTask(archive) == .alreadyArchived(id: archive.taskID))
        #expect(store.entry(id: id)?.line == "记住这件事")
        #expect(try store.deleteNote(id: id))
        #expect(store.entries().map(\.id) == [archive.taskID])
    }

    @Test("同一任务号出现几节(写到一半又重写):取最后一节写全的")
    func lastCompleteSectionWins() throws {
        let store = makeStore()
        let full = MemoryMarkdown.render(sampleArchive(), archivedAt: at())
        let half = String(full.prefix { $0 != "步" })  // 截在「步骤」之前:没有「原文」一行
        try FileManager.default.createDirectory(at: store.tasksDirectory, withIntermediateDirectories: true)
        try (half + "\n" + full + "\n" + half).write(to: store.tasksDirectory.appendingPathComponent("2026-12.md"),
                                                       atomically: false, encoding: .utf8)
        #expect(store.entries().count == 1)
        #expect(store.taskArchive(taskID: "t-8f3a00000000") == sampleArchive())
    }

    @Test("只有写全的才算已有:半节之后照样写进去,读回取写全的那节")
    func halfSectionDoesNotBlockRewrite() throws {
        let store = makeStore()
        let full = MemoryMarkdown.render(sampleArchive(), archivedAt: at())
        let half = String(full.prefix { $0 != "步" })
        try FileManager.default.createDirectory(at: store.tasksDirectory, withIntermediateDirectories: true)
        try half.write(to: store.tasksDirectory.appendingPathComponent("2026-12.md"), atomically: false, encoding: .utf8)
        #expect(try store.archiveTask(sampleArchive()) == .written(id: "t-8f3a00000000"))
        #expect(store.taskArchive(taskID: "t-8f3a00000000") == sampleArchive())
        #expect(try store.archiveTask(sampleArchive()) == .alreadyArchived(id: "t-8f3a00000000"))
    }

    @Test("工具名带冒号、反斜杠也读得回")
    func toolNamesWithColons() throws {
        let store = makeStore()
        let archive = TaskArchive(taskID: "t-000000000009", kind: "files", instruction: "x", outcome: .completed,
                                  endedAt: at(), steps: [.init(tool: "mcp:files\\list", note: "列了:3 个"), .init(tool: "look", note: "")])
        try store.archiveTask(archive)
        #expect(store.taskArchive(taskID: archive.taskID)?.steps == archive.steps)
    }

    @Test("刷盘只碰写过的任务档案、检查点存档与所在目录(新建目录连同父目录);笔记不算;刷完清空")
    func flushOnlyDirty() throws {
        let store = makeStore()
        try store.saveNote(MemoryNote(text: "记一下", ledgerSeq: 1, inputID: "i-1", savedAt: at()))
        let parent = store.directory.deletingLastPathComponent().path
        #expect(store.pendingFlush.files.isEmpty)
        try store.archiveTask(sampleArchive())
        try store.saveCheckpoint(CheckpointArchive(text: sampleCheckpoint, journalID: "20261212-140310-a1b2c3", ledgerSeq: 7,
                                                   recordedAt: at()))
        let pending = store.pendingFlush
        #expect(pending.files.count == 2)
        #expect(pending.files.contains(store.tasksDirectory.appendingPathComponent("2026-12.md").path))
        #expect(pending.files.allSatisfy { !$0.contains("/notes/") })
        // 新建的记忆目录在父目录里多了一项:父目录、记忆目录、两个子目录都待刷(笔记先建的记忆目录也算)
        #expect(pending.directories.isSuperset(of: [parent, store.directory.path, store.tasksDirectory.path,
                                                    store.checkpointsDirectory.path]))
        store.flushToDisk()
        #expect(store.pendingFlush.files.isEmpty && store.pendingFlush.directories.isEmpty)
        // 已有的不再写:没有新的待刷
        try store.archiveTask(sampleArchive())
        #expect(store.pendingFlush.files.isEmpty)
    }

    @Test("刷盘时打不开的放回待刷、交回给调用方记警告;已经被删的不放回")
    func flushKeepsUnopenable() throws {
        let store = makeStore()
        try store.archiveTask(sampleArchive())
        let file = store.tasksDirectory.appendingPathComponent("2026-12.md").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file)
        #expect(store.flushToDisk() == [file])
        #expect(store.pendingFlush.files == [file])
        #expect(store.pendingFlush.directories.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        #expect(store.flushToDisk().isEmpty)
        #expect(store.pendingFlush.files.isEmpty)
        // 删掉的:没东西可刷,不放回
        try store.saveCheckpoint(CheckpointArchive(text: sampleCheckpoint, journalID: "20261212-140310-a1b2c3", ledgerSeq: 7,
                                                   recordedAt: at()))
        let checkpoint = try #require(store.pendingFlush.files.first)
        try FileManager.default.removeItem(atPath: checkpoint)
        #expect(store.flushToDisk().isEmpty)
        #expect(store.pendingFlush.files.isEmpty && store.pendingFlush.directories.isEmpty)
    }
}

enum TaskArchiveFixtures {
    static let unreadable = "读不出"
}
