import Foundation
import Testing
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 旧任务的步骤补内容:什么时候去读、读不出怎么办、补在哪几步上
@MainActor
@Suite("旧任务的步骤补内容", .timeLimit(.minutes(1)))
struct TaskStepBackfillTests {
    /// 读过哪几份
    private actor Reads {
        private(set) var ids: [String] = []
        func add(_ id: String) { ids.append(id) }
    }

    private func board(_ taskID: String, journal: String?, steps: [String]) throws -> TaskLedger {
        let board = TaskLedger()
        var bodies = [("task.desktop", #"{"instruction":"x"}"#)]
        bodies.append(("task.progress", journal.map { #"{"phase":"start","journalID":"\#($0)"}"# } ?? #"{"phase":"start"}"#))
        bodies += steps.map { ("task.progress", $0) }
        for (index, body) in bodies.enumerated() {
            try board.apply(TaskBoardEvent(seq: index + 1, type: body.0, subject: taskID, source: index == 0 ? "main" : "desktop",
                                           recordedAt: Double(index), body: Data(body.1.utf8)))
        }
        return board
    }

    private let old = #"{"phase":"step","tool":"run_script","note":"退出码 0","callID":"c1"}"#

    @Test("会话文件读不到:步骤保持动作,不崩、不重试")
    func unreadableJournal() async throws {
        let ledger = try board("t", journal: "j", steps: [old])
        let reads = Reads()
        let signal = ChangeSignal()
        var drained = false
        let backfill = TaskStepBackfill { id in
            await reads.add(id)
            return [:]
        }
        backfill.onDrained = {
            drained = true
            signal.fire()
        }
        let card = try #require(ledger.card(taskID: "t"))
        backfill.request(card)
        try await signal.until { drained }
        backfill.request(card)
        #expect(await reads.ids == ["j"])
        let step = try #require(TaskFeedBridge.entry(card, fills: backfill.fills(for: card)).steps.first)
        #expect(ActivityText(step: step).line == "已执行")
        #expect(PhoneTaskSource.contractCard(card, fills: backfill.fills(for: card)).version == Int64(card.lastEventSeq))
    }

    @Test("不用补的不去读:每一步都有说明、没有会话记录 id、没有调用 id")
    func readsOnlyWhenNeeded() async throws {
        let described = #"{"phase":"step","tool":"run_script","note":"退出码 0","callID":"c1","detail":"列出桌面","ok":true}"#
        let noCall = #"{"phase":"step","tool":"run_script","note":"退出码 0"}"#
        let reads = Reads()
        let backfill = TaskStepBackfill { id in
            await reads.add(id)
            return [:]
        }
        let ledgers = [try board("a", journal: "ja", steps: [described]), try board("b", journal: nil, steps: [old]),
                       try board("c", journal: "jc", steps: [noCall])]
        ledgers.flatMap(\.allCards).forEach(backfill.request)
        // 排在它们后面的一份读到了,前面的要是会读,早该读了
        let signal = ChangeSignal()
        var drained = false
        backfill.onDrained = {
            drained = true
            signal.fire()
        }
        try board("d", journal: "jd", steps: [old]).allCards.forEach(backfill.request)
        try await signal.until { drained }
        #expect(await reads.ids == ["jd"])
    }

    @Test("补在没有说明的步骤上;有说明的步骤、还在跑的步骤的状态照看板的")
    func fillsOnlyWhatIsMissing() throws {
        let running = #"{"phase":"stepStart","tool":"run_script","callID":"c3","detail":"移文件"}"#
        let described = #"{"phase":"step","tool":"run_script","note":"退出码 0","callID":"c2","detail":"列出桌面","ok":true}"#
        let card = try #require(try board("t", journal: "j", steps: [old, described, running]).card(taskID: "t"))
        let fills = ["c1", "c2", "c3"].reduce(into: TaskStepBackfill.Fills()) { $0[$1] = TaskStepFill(detail: "补的", ok: false, note: "未执行:命令太长") }
        let steps = TaskFeedBridge.entry(card, fills: fills).steps
        #expect(steps.first.map { ActivityText(step: $0).line } == "未执行 补的" && steps[1].detail == "列出桌面" && steps[1].state == .ok)
        #expect(steps.last?.detail == "移文件")
    }
}
