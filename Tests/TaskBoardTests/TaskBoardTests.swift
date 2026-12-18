import Foundation
import Testing
import TestWaits
@testable import TaskBoard

/// 任务看板(ADR-0024 4.6):一段事件进,断言卡上的状态。
@Suite("TaskLedger", .timeLimit(.minutes(1)))
struct TaskBoardTests {
    private func board(_ script: EventScript) -> (TaskLedger, [TaskBoardRejection]) {
        let board = TaskLedger()
        let rejections = board.replay(script.events)
        return (board, rejections)
    }

    @Test("失败原因「原地打转」:写法 stuck,往返不变")
    func stuckReason() {
        #expect(TaskFailureReason(rawValue: "stuck") == .stuck)
        #expect(TaskFailureReason.stuck.rawValue == "stuck")
    }

    @Test("派活建卡进「已派」,经手是事件的来源")
    func dispatchCreatesCard() throws {
        var script = EventScript()
        script.dispatch("t1", instruction: "整理下载文件夹")
        let (board, rejections) = board(script)
        #expect(rejections.isEmpty)
        let card = try #require(board.card(taskID: "t1"))
        #expect(card.kind == "desktop")
        #expect(card.instruction == "整理下载文件夹")
        #expect(card.column == .dispatched)
        #expect(card.worker == nil)
        #expect(card.dispatchedAt == 1001)
        #expect(card.handlings == [TaskHandling(seq: 1, actor: "main", at: 1001, action: .moved(to: .dispatched))])
    }

    @Test("进度与结果推着卡走列:已派 → 进行中 ⇄ 等放行 → 完成")
    func lifecycleToCompleted() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.progress("t1", "start")
        script.progress("t1", "step", tool: "click", note: "点了新建")
        script.progress("t1", "approvalPending")
        script.progress("t1", "approvalSettled")
        script.progress("t1", "step", tool: "type_text", note: "输入了标题")
        script.completed("t1", conclusion: "备忘录已建好")
        let (board, rejections) = board(script)
        #expect(rejections.isEmpty)
        let card = try #require(board.card(taskID: "t1"))
        #expect(card.column == .completed)
        #expect(card.worker == "desktop")
        #expect(card.startedAt == 1002)
        #expect(card.endedAt == 1007)
        #expect(card.conclusion == "备忘录已建好")
        #expect(card.journalID == "j-t1")
        #expect(card.noticesRead == 1 && card.noticesUnread == 0)
        #expect(card.steps.map(\.tool) == ["click", "type_text"])
        #expect(card.steps.map(\.note) == ["点了新建", "输入了标题"])
        #expect(card.handlings.map(\.action) == [
            .moved(to: .dispatched), .moved(to: .running), .stepped, .moved(to: .awaitingApproval),
            .moved(to: .running), .stepped, .moved(to: .completed),
        ])
        #expect(card.handlings.map(\.seq) == Array(1...7))
        #expect(card.handlings.map(\.actor) == ["main"] + Array(repeating: "desktop", count: 6))
    }

    @Test("失败按原因分列:已停止进「已停止」,其余进「失败」")
    func failedAndStopped() throws {
        var script = EventScript()
        script.dispatch("a")
        script.progress("a", "start")
        script.failed("a", reason: "stopped")
        script.dispatch("b")
        script.progress("b", "start")
        script.failed("b", reason: "approvalDenied")
        script.dispatch("c")
        script.failed("c", reason: "某种新原因")
        let (board, rejections) = board(script)
        #expect(rejections.isEmpty)
        #expect(board.card(taskID: "a")?.column == .stopped)
        #expect(board.card(taskID: "a")?.failureReason == .stopped)
        #expect(board.card(taskID: "b")?.column == .failed)
        #expect(board.card(taskID: "b")?.failureReason == .approvalDenied)
        #expect(board.card(taskID: "c")?.column == .failed)
        #expect(board.card(taskID: "c")?.failureReason == .other("某种新原因"))
    }

    @Test("捎话、停止、没送到只添经手、不换列")
    func noticeStopUndeliveredOnlyAddHandlings() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.progress("t1", "start")
        script.add("task.desktop.notice", "t1", from: "main", body: #"{"text":"顺便存一下"}"#)
        script.add("task.desktop.stop", "t1", from: "main")
        script.failed("t1", reason: "stopped")
        script.add("task.desktop.notice", "t1", from: "main", body: #"{"text":"再补一句"}"#)
        script.add("task.undelivered", "t1", from: "desktop")
        let (board, rejections) = board(script)
        #expect(rejections.isEmpty)
        let card = try #require(board.card(taskID: "t1"))
        #expect(card.column == .stopped)
        #expect(card.handlings.map(\.action) == [
            .moved(to: .dispatched), .moved(to: .running), .notice, .stop, .moved(to: .stopped), .notice, .undelivered,
        ])
        #expect(card.handlings[2].actor == "main")
        #expect(card.handlings[6].actor == "desktop")
    }

    @Test("结果事件没有卡:照样建卡,任务说明写「读不出」,直接进完成或失败")
    func orphanResultCreatesCard() throws {
        var script = EventScript()
        script.add("task.desktop", "t1", from: "main", body: "不是 JSON")  // 任务事件读不出,被跳过
        script.failed("t1", reason: "processRestart", from: "app")
        script.completed("t2")
        let (board, rejections) = board(script)
        #expect(rejections.map(\.seq) == [1])
        let failed = try #require(board.card(taskID: "t1"))
        #expect(failed.instruction == TaskCard.unreadableInstruction)
        #expect(failed.kind == nil)
        #expect(failed.column == .failed)
        #expect(failed.failureReason == .processRestart)
        #expect(failed.worker == nil)  // 补发的失败不是干活 Agent 推的
        #expect(failed.handlings == [TaskHandling(seq: 2, actor: "app", at: 1002, action: .moved(to: .failed))])
        #expect(board.card(taskID: "t2")?.column == .completed)
    }

    @Test("补发的进程重启失败:卡留着已走的步骤,进「失败」,谁在做不变")
    func restartFailureKeepsSteps() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.progress("t1", "start")
        script.progress("t1", "step", tool: "click", note: "点了一下")
        script.failed("t1", reason: "processRestart", from: "app")
        let (board, _) = board(script)
        let card = try #require(board.card(taskID: "t1"))
        #expect(card.column == .failed)
        #expect(card.steps.count == 1)
        #expect(card.worker == "desktop")
        #expect(card.handlings.last?.actor == "app")
    }

    @Test("套不上的事件带序号记错、跳过,其余照常处理")
    func mismatchesAreSkipped() throws {
        var script = EventScript()
        script.add("webhook.github", "x", from: "github")                       // 1 不是任务事件
        script.add("task.desktop", nil, from: "main", body: #"{"instruction":"x"}"#)  // 2 没有任务号
        script.progress("ghost", "start")                                        // 3 没有卡
        script.dispatch("t1")                                                    // 4
        script.dispatch("t1")                                                    // 5 重复派活
        script.progress("t1", "approvalPending")                                 // 6 还没开工
        script.progress("t1", "start")                                           // 7
        script.progress("t1", "step")                                            // 8 步骤没工具名
        script.add("task.research.notice", "t1", from: "main", body: "{}")       // 9 类型对不上
        script.completed("t1")                                                   // 10
        script.progress("t1", "step", tool: "click")                             // 11 已经结束
        script.completed("t1")                                                   // 12 已经结束
        script.add("task.progress.x", "t1", from: "desktop")                     // 13 写法不对
        let (board, rejections) = board(script)
        #expect(rejections.map(\.seq) == [1, 2, 3, 5, 6, 8, 9, 11, 12, 13])
        #expect(board.rejections == rejections)
        let card = try #require(board.card(taskID: "t1"))
        #expect(card.column == .completed)
        #expect(card.handlings.map(\.seq) == [4, 7, 10])
        #expect(board.allCards.map(\.taskID) == ["t1"])
    }

    @Test("步骤要在进行中或等放行时才走;没送到要求任务已结束")
    func stepAndUndeliveredNeedRightColumn() throws {
        var script = EventScript()
        script.dispatch("t1")
        script.progress("t1", "step", tool: "click")          // 2 还没开工
        script.add("task.undelivered", "t1", from: "desktop") // 3 还没结束
        script.progress("t1", "start")
        script.add("task.undelivered", "t1", from: "desktop") // 5 进行中
        script.progress("t1", "approvalPending")
        script.progress("t1", "step", tool: "look")           // 7 等放行时可以走
        script.progress("t1", "approvalSettled")
        script.completed("t1")
        script.add("task.undelivered", "t1", from: "desktop") // 10 已结束:收下
        let (board, rejections) = board(script)
        #expect(rejections.map(\.seq) == [2, 3, 5])
        let card = try #require(board.card(taskID: "t1"))
        #expect(card.steps.map(\.tool) == ["look"])
        #expect(card.handlings.last?.action == .undelivered)
    }

    @Test("补发的特殊处理只认组装根来源:别的来源报进程重启照常改「谁在做」")
    func restartFailureOnlyFromAppSource() throws {
        var script = EventScript()
        script.dispatch("a")
        script.progress("a", "start")
        script.failed("a", reason: "processRestart", from: "desktop2")
        script.dispatch("b")
        script.progress("b", "start")
        script.failed("b", reason: "processRestart", from: "vela")
        let board = TaskLedger(appSource: "vela")
        #expect(board.replay(script.events).isEmpty)
        #expect(board.card(taskID: "a")?.worker == "desktop2")
        #expect(board.card(taskID: "b")?.worker == "desktop")
    }

    @Test("同一段事件喂两块新看板,卡逐项相同(不看时钟、不取随机数)")
    func replayIsDeterministic() {
        var script = EventScript()
        script.dispatch("a")
        script.dispatch("b", kind: "research", instruction: "查天气")
        script.progress("a", "start")
        script.progress("b", "start", from: "research")
        script.progress("a", "step", tool: "click", note: "点")
        script.failed("b", reason: "error", from: "research")
        let first = TaskLedger()
        first.replay(script.events)
        let second = TaskLedger()
        second.replay(script.events)
        #expect(first.allCards == second.allCards)
        #expect(first.allCards.map(\.taskID) == ["a", "b"])
    }

    @Test("订阅状态变化:每次卡变了推一份新状态")
    func cardChangesStream() async throws {
        let board = TaskLedger()
        let changes = board.cardChanges()
        var script = EventScript()
        script.dispatch("t1")
        script.progress("t1", "start")
        script.completed("t1")
        board.replay(script.events)
        // 等三份状态:流里少推了(实现退化)时到上限报红、按「一份都没等到」往下走,不再挂住。
        // 数组在闭包里攒、交回来,不与到上限后留在原地的那个子任务共用
        let columns = await TestWaits.bounded { () -> [TaskColumn] in
            var collected: [TaskColumn] = []
            for await card in changes {
                collected.append(card.column)
                if collected.count == 3 { break }
            }
            return collected
        } ?? []
        #expect(columns == [.dispatched, .running, .completed])
    }

    @Test("类型名:任务事件按事件表认,系统后缀不当 kind")
    func eventTypeParsing() {
        #expect(TaskEventType("task.desktop") == .dispatch(kind: "desktop"))
        #expect(TaskEventType("task.desktop.notice") == .notice(kind: "desktop"))
        #expect(TaskEventType("task.desktop.stop") == .stop(kind: "desktop"))
        #expect(TaskEventType("task.progress") == .progress)
        #expect(TaskEventType("task.completed") == .completed)
        #expect(TaskEventType("task.failed") == .failed)
        #expect(TaskEventType("task.undelivered") == .undelivered)
        for bad in ["task", "task.", "task.notice", "task.stop", "task.progress.notice", "task.desktop.x", "input.typed", "task.a.b.c"] {
            #expect(TaskEventType(bad) == nil, "\(bad)")
        }
        #expect(TaskEventType.completed.isResult && TaskEventType.failed.isResult)
        #expect(!TaskEventType.undelivered.isResult)
    }

    @Test("看板是叶子:Sources/TaskBoard 只 import Foundation")
    func standaloneImports() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("Sources/TaskBoard")
        let files = (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects ?? [])
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        let importLine = /^(?:@\w+\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(\w+)/
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard let match = trimmed.firstMatch(of: importLine) else { continue }
                #expect(match.1 == "Foundation", "\(file.lastPathComponent): \(trimmed)")
            }
        }
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        #expect(manifest.contains(#".target(name: "TaskBoard"),"#))
    }
}
