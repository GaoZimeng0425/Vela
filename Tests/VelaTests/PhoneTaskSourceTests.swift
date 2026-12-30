import Foundation
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import TaskBoard
import Testing
import TestWaits
@testable import Vela

/// 手机端任务看板的数据源(ADR-0036 第 3.3 节):对着真的 `TaskLedger` 折卡(每种列、每种失败原因、
/// 用量与捎话计数、经手记录五种动作、version 单调),停止与一步全文接注入的闭包,装配清单。
@MainActor
@Suite("PhoneTaskSource", .timeLimit(.minutes(5)))
struct PhoneTaskSourceTests {
    /// 停止与读步骤的记号(闭包在 Rig 初始化里创建,捕获它而不是未初始化完的 self)
    @MainActor
    private final class Recorder {
        var stopped: [String] = []
        /// 干活 Agent 接上了没有(没接上时停止发不出去)
        var stoppable = true
        var changes = 0
        var detailCalls: [(journalID: String, callID: String)] = []
        /// 会话记录 id|调用号 → (全文, 用量)
        var answers: [String: (text: String, usage: TaskTokenUsage?)] = [:]

        /// 一步全文的假读法:记下递进来的两个号,回备好的全文
        func stepDetail(journalID: String, callID: String) -> String? {
            detailCalls.append((journalID, callID))
            return answers["\(journalID)|\(callID)"]?.text
        }

        /// 一步用量的假读法
        func stepUsage(journalID: String, callID: String) -> TaskTokenUsage? {
            answers["\(journalID)|\(callID)"]?.usage
        }
    }

    /// 一本真账本与接好注入闭包的数据源(变化计数记在本对象上)
    @MainActor
    final class Rig {
        let ledger = TaskLedger()
        private let recorder = Recorder()
        var stopped: [String] { recorder.stopped }
        func setStoppable(_ value: Bool) { recorder.stoppable = value }
        var changes: Int { recorder.changes }
        var detailCalls: [(journalID: String, callID: String)] { recorder.detailCalls }
        let source: PhoneTaskSource

        init() {
            let recorder = self.recorder
            source = PhoneTaskSource.wired(
                ledger: ledger,
                stop: { taskID in
                    guard recorder.stoppable else { return false }
                    recorder.stopped.append(taskID)
                    return true
                },
                stepDetail: { journalID, callID in await recorder.stepDetail(journalID: journalID, callID: callID) },
                stepUsage: { journalID, callID in await recorder.stepUsage(journalID: journalID, callID: callID) }).source
            source.onChange = { recorder.changes += 1 }
        }

        func answer(_ journalID: String, _ callID: String, text: String, usage: TaskTokenUsage? = nil) {
            recorder.answers["\(journalID)|\(callID)"] = (text, usage)
        }

        /// 按序喂事件,逐笔 apply(卡跟着走一笔,适配器的变化计数逐笔涨)
        func apply(_ build: (inout TaskScript) -> Void) throws {
            var script = TaskScript()
            build(&script)
            for event in script.events {
                try ledger.apply(event)
            }
        }

        /// 一张卡折成契约后的样子
        func contract(_ taskID: String) throws -> Vela_Remote_V1_TaskCard {
            PhoneTaskSource.contractCard(try #require(ledger.card(taskID: taskID)))
        }
    }

    /// 事件写法(照 TaskBoardTests 的 EventScript,那份在别的测试目标里引不过来):
    /// 按序号递增,收到时刻 = 1000 + 序号
    struct TaskScript {
        private(set) var events: [TaskBoardEvent] = []

        var nextSeq: Int { events.count + 1 }

        @discardableResult
        mutating func add(_ type: String, _ subject: String, from source: String, body: String = "{}") -> TaskBoardEvent {
            let event = TaskBoardEvent(seq: nextSeq, type: type, subject: subject, source: source,
                                       recordedAt: 1000 + Double(nextSeq), body: Data(body.utf8))
            events.append(event)
            return event
        }

        mutating func dispatch(_ id: String, kind: String = "desktop", instruction: String,
                               from source: String = "main") {
            add("task.\(kind)", id, from: source, body: #"{"instruction":"\#(instruction)"}"#)
        }

        mutating func progress(_ id: String, _ phase: String, tool: String? = nil, note: String? = nil,
                               callID: String? = nil, journalID: String? = nil, detail: String? = nil, ok: Bool? = nil,
                               from source: String = "desktop") {
            var fields = [#""phase":"\#(phase)""#]
            if let tool { fields.append(#""tool":"\#(tool)""#) }
            if let note { fields.append(#""note":"\#(note)""#) }
            if let callID { fields.append(#""callID":"\#(callID)""#) }
            if let journalID { fields.append(#""journalID":"\#(journalID)""#) }
            if let detail { fields.append(#""detail":"\#(detail)""#) }
            if let ok { fields.append(#""ok":\#(ok)"#) }
            add("task.progress", id, from: source, body: "{\(fields.joined(separator: ","))}")
        }

        mutating func completed(_ id: String, conclusion: String, journalID: String? = nil,
                                noticesRead: Int? = nil, noticesUnread: Int? = nil,
                                usage: String? = nil, from source: String = "desktop") {
            var fields = [#""conclusion":"\#(conclusion)""#]
            if let journalID { fields.append(#""journalID":"\#(journalID)""#) }
            if let noticesRead { fields.append(#""noticesRead":\#(noticesRead)"#) }
            if let noticesUnread { fields.append(#""noticesUnread":\#(noticesUnread)"#) }
            if let usage { fields.append(#""usage":\#(usage)"#) }
            add("task.completed", id, from: source, body: "{\(fields.joined(separator: ","))}")
        }

        mutating func failed(_ id: String, reason: String, detail: String? = nil, journalID: String? = nil,
                             usage: String? = nil, from source: String = "desktop") {
            var fields = [#""reason":"\#(reason)""#]
            if let detail { fields.append(#""detail":"\#(detail)""#) }
            if let journalID { fields.append(#""journalID":"\#(journalID)""#) }
            if let usage { fields.append(#""usage":\#(usage)"#) }
            add("task.failed", id, from: source, body: "{\(fields.joined(separator: ","))}")
        }

        mutating func notice(_ id: String, kind: String = "desktop", text: String, from source: String = "main") {
            add("task.\(kind).notice", id, from: source, body: #"{"text":"\#(text)"}"#)
        }

        mutating func stop(_ id: String, kind: String = "desktop", from source: String = "main") {
            add("task.\(kind).stop", id, from: source)
        }

        mutating func undelivered(_ id: String, from source: String = "main") {
            add("task.undelivered", id, from: source)
        }
    }

    private static let usageJSON = #"{"input":100,"output":20,"cachedInput":80,"reasoningOutput":5,"total":120}"#

    // MARK: - 折卡

    @Test("折卡:一张卡从已派走到完成,列与列名、三个时刻、步骤、结论、用量与捎话计数都在")
    func foldFullLifecycle() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-1", instruction: "整理桌面")
            script.progress("t-1", "start", journalID: "j-1")
            script.progress("t-1", "step", tool: "look_up", note: "查到了", callID: "c-1")
            script.progress("t-1", "approvalPending")
            script.progress("t-1", "approvalSettled")
            script.progress("t-1", "step", tool: "act", note: "做完了", callID: "c-2")
            script.completed("t-1", conclusion: "桌面已整理", journalID: "j-1",
                             noticesRead: 1, noticesUnread: 2, usage: Self.usageJSON)
        }
        let card = try rig.contract("t-1")
        #expect(card.taskID == "t-1" && card.kind == "desktop" && card.instruction == "整理桌面")
        #expect(card.column == .completed && card.columnLabel == "完成")
        #expect(card.worker == "desktop")
        #expect(card.dispatchedAtMs == 1_001_000 && card.startedAtMs == 1_002_000 && card.endedAtMs == 1_007_000)
        #expect(card.steps.count == 2 && card.stepCount == 2)
        #expect(card.steps[0].seq == 3 && card.steps[0].tool == "look_up" && card.steps[0].note == "查到了")
        #expect(card.steps[0].atMs == 1_003_000 && card.steps[0].callID == "c-1")
        #expect(card.steps[1].callID == "c-2")
        #expect(card.conclusion == "桌面已整理")
        #expect(!card.hasFailure) // 完成的卡没有失败
        #expect(card.hasUsage && card.usage.input == 100 && card.usage.output == 20)
        #expect(card.usage.hasCachedInput && card.usage.cachedInput == 80) // 输入含命中缓存的部分,原样带
        #expect(card.usage.hasReasoningOutput && card.usage.reasoningOutput == 5)
        #expect(card.usage.total == 120)
        #expect(card.hasNoticesRead && card.noticesRead == 1)
        #expect(card.hasNoticesUnread && card.noticesUnread == 2)
        // version = 最后一笔经手的 seq
        #expect(card.version == 7 && card.handlings.count == 7)
    }

    @Test("折卡:一步开始就下发(进行中),走完同一行改状态、行号不变;卡的版本每次都变大,手机才不会当成旧的丢掉")
    func foldStepProgress() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-1", instruction: "列桌面")
            script.progress("t-1", "start", journalID: "j-1")
            script.progress("t-1", "stepStart", tool: "run_script", callID: "c-1", detail: "列出桌面")
        }
        let begun = try rig.contract("t-1")
        #expect(begun.steps.map(\.seq) == [3] && begun.steps[0].state == .running)
        #expect(begun.steps[0].action == "终端" && begun.steps[0].detail == "列出桌面" && begun.steps[0].tool == "run_script")
        var script = TaskScript()
        for _ in 1...3 { script.add("占位", "t-1", from: "desktop") }
        script.progress("t-1", "step", tool: "run_script", note: "退出码 2:没有", callID: "c-1", detail: "列出桌面", ok: false)
        try rig.ledger.apply(try #require(script.events.last))
        let done = try rig.contract("t-1")
        #expect(done.steps.map(\.seq) == [3] && done.steps[0].state == .failed && done.steps[0].note == "退出码 2:没有")
        #expect(begun.version == 3 && done.version == 4 && done.stepCount == 1)
    }

    @Test("折卡:第一轮不给轮次,接着做的给第几轮")
    func foldRound() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-1", instruction: "列桌面")
            script.completed("t-1", conclusion: "好了")
        }
        #expect(try !rig.contract("t-1").hasRound)
        var script = TaskScript()
        for _ in 1...2 { script.add("占位", "t-1", from: "desktop") }
        script.add("task.progress", "t-1", from: "desktop", body: #"{"phase":"restart","round":2}"#)
        try rig.ledger.apply(try #require(script.events.last))
        let again = try rig.contract("t-1")
        #expect(again.round == 2 && again.column == .dispatched)
    }

    @Test("折卡:旧事件(没有说明、没报成没成)也有动作名与状态,「退出码 0」不当说明")
    func foldLegacySteps() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-1", instruction: "x")
            script.progress("t-1", "start")
            script.progress("t-1", "step", tool: "run_script", note: "退出码 0", callID: "c-1")
            script.progress("t-1", "step", tool: "open_app", note: "已打开备忘录", callID: "c-2")
        }
        let steps = try rig.contract("t-1").steps
        #expect(steps.map(\.action) == ["终端", "打开应用"] && steps.map(\.detail) == ["", "已打开备忘录"])
        #expect(steps.allSatisfy { $0.state == .ok })
    }

    @Test("折卡:每种失败原因(认不得的原文进 raw)、text 用 Mac 拼好的那句;已停止进「已停止」列")
    func foldFailures() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-a", instruction: "一")
            script.failed("t-a", reason: "stepsExhausted", detail: "试了 3 次")
            script.dispatch("t-b", instruction: "二")
            script.failed("t-b", reason: "没见过的怪原因")
            script.dispatch("t-c", instruction: "三")
            script.stop("t-c")
            script.failed("t-c", reason: "stopped", detail: "用户停的")
        }
        let exhausted = try rig.contract("t-a")
        #expect(exhausted.column == .failed && exhausted.failure.reason == .stepsExhausted)
        #expect(exhausted.failure.raw.isEmpty && exhausted.failure.detail == "试了 3 次")
        #expect(exhausted.failure.text == "步数用尽:试了 3 次")

        let odd = try rig.contract("t-b")
        #expect(odd.failure.reason == .other)
        #expect(odd.failure.raw == "没见过的怪原因" && odd.failure.text == "没见过的怪原因")

        let stopped = try rig.contract("t-c")
        #expect(stopped.column == .stopped && stopped.columnLabel == "已停止")
        #expect(stopped.failure.reason == .stopped && stopped.failure.text == "已停止:用户停的")
    }

    @Test("折卡:没报的都留缺省(用量、捎话计数、时刻、步骤调用号);结果先到的孤儿卡 kind 空 instruction「读不出」")
    func foldDefaultsAndOrphan() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-1", instruction: "慢慢做")
            script.progress("t-1", "start", journalID: "j-1")
            script.progress("t-1", "step", tool: "act", note: "没有调用号的旧进度")
            script.failed("t-1", reason: "error")
            // 结果先到、没有任务事件:照样建卡,任务说明「读不出」
            script.add("task.completed", "t-x", from: "desktop",
                       body: #"{"conclusion":"做完了"}"#)
        }
        let failed = try rig.contract("t-1")
        #expect(!failed.hasUsage && !failed.hasNoticesRead && !failed.hasNoticesUnread)
        #expect(failed.dispatchedAtMs > 0 && failed.startedAtMs > 0 && failed.endedAtMs > 0)
        #expect(failed.steps[0].callID.isEmpty) // 早先的进度没有调用号,不能点开
        #expect(failed.failure.detail.isEmpty)

        let orphan = try rig.contract("t-x")
        #expect(orphan.kind.isEmpty && orphan.instruction == "读不出")
        #expect(orphan.dispatchedAtMs == 0 && orphan.startedAtMs == 0)
        #expect(orphan.conclusion == "做完了")
    }

    @Test("折卡:经手记录五种动作(谁、何时、做了什么、推到哪列、Mac 写的那句),按 seq 升序")
    func foldHandlings() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-1", instruction: "全动作") // 1 moved 已派(main)
            script.progress("t-1", "start", journalID: "j-1") // 2 moved 进行中(desktop)
            script.progress("t-1", "step", tool: "act", note: "走一步") // 3 stepped
            script.notice("t-1", text: "带的话") // 4 notice(main)
            script.stop("t-1") // 5 stop(main)
            script.failed("t-1", reason: "stopped") // 6 moved 已停止(desktop)
            script.undelivered("t-1") // 7 undelivered(任务已结束)
        }
        let card = try rig.contract("t-1")
        let handlings = card.handlings
        #expect(handlings.count == 7)
        #expect(handlings.map(\.seq) == [1, 2, 3, 4, 5, 6, 7]) // 按 seq 升序
        // 建卡:推进「已派」
        #expect(handlings[0].action == .moved && handlings[0].movedTo == .dispatched)
        #expect(handlings[0].actor == "main" && handlings[0].atMs == 1_001_000)
        #expect(handlings[0].text == "推到「已派」")
        // 开工:推到「进行中」
        #expect(handlings[1].action == .moved && handlings[1].movedTo == .running && handlings[1].actor == "desktop")
        #expect(handlings[1].text == "推到「进行中」")
        // 走一步、捎话
        #expect(handlings[2].action == .stepped && handlings[2].text == "走了一步")
        #expect(handlings[3].action == .notice && handlings[3].text == "捎话" && handlings[3].actor == "main")
        // 停止请求
        #expect(handlings[4].action == .stop && handlings[4].text == "要求停止")
        // 已停止
        #expect(handlings[5].action == .moved && handlings[5].movedTo == .stopped)
        // 没送到
        #expect(handlings[6].action == .undelivered && handlings[6].text == "捎话或停止没送到")
        // version 跟着最后一笔经手
        #expect(card.version == 7)
    }

    @Test("折卡:没结束的三列(已派、进行中、等放行)的列与列名、谁在做")
    func foldOpenColumns() throws {
        let rig = Rig()
        try rig.apply { $0.dispatch("t-1", instruction: "还没开工") }
        var card = try rig.contract("t-1")
        #expect(card.column == .dispatched && card.columnLabel == "已派" && card.worker.isEmpty)

        try rig.apply { $0.progress("t-1", "start", journalID: "j-1") }
        card = try rig.contract("t-1")
        #expect(card.column == .running && card.columnLabel == "进行中" && card.worker == "desktop")

        try rig.apply { $0.progress("t-1", "approvalPending") }
        card = try rig.contract("t-1")
        #expect(card.column == .awaitingApproval && card.columnLabel == "等放行")
        try rig.apply { $0.progress("t-1", "approvalSettled") }
        #expect(try rig.contract("t-1").column == .running)
    }

    @Test("version 单调:每一笔事件都让契约卡上的 version 变大")
    func versionIncreasesWithEveryEvent() throws {
        let rig = Rig()
        var versions: [Int64] = []
        var script = TaskScript()
        script.dispatch("t-1", instruction: "一步步来")
        script.progress("t-1", "start", journalID: "j-1")
        script.progress("t-1", "step", tool: "act", note: "一步")
        script.notice("t-1", text: "带的话")
        script.completed("t-1", conclusion: "好了", usage: Self.usageJSON) // 用量随结果事件到卡上
        for event in script.events {
            try rig.ledger.apply(event)
            versions.append(try rig.contract("t-1").version)
        }
        #expect(versions == [1, 2, 3, 4, 5])
        #expect(zip(versions, versions.dropFirst()).allSatisfy { $0.0 < $0.1 })
    }

    // MARK: - 变化通知

    @Test("卡变了叫一次 onChange;没流打开时服务不订阅,适配器照叫(服务自己决定听不听)")
    func onChangeFiresOnCardChange() async throws {
        let rig = Rig()
        try rig.apply { $0.dispatch("t-1", instruction: "看一眼") }
        #expect(await TestWaits.untilOnMain { rig.changes >= 1 })
        try rig.apply { $0.progress("t-1", "start", journalID: "j-1") }
        #expect(await TestWaits.untilOnMain { rig.changes >= 2 })
    }

    // MARK: - 停止与一步全文

    @Test("停止:在跑的与等放行的都发出(接注入的那一路);已结束的拒在外面不发;没有的回没有")
    func stopRouting() throws {
        let rig = Rig()
        try rig.apply { script in
            script.dispatch("t-run", instruction: "在跑")
            script.progress("t-run", "start", journalID: "j-1")
            script.dispatch("t-wait", instruction: "等放行")
            script.progress("t-wait", "start", journalID: "j-2")
            script.progress("t-wait", "approvalPending")
            script.dispatch("t-done", instruction: "已结束")
            script.completed("t-done", conclusion: "完了")
        }
        #expect(rig.source.stop(taskID: "t-run") == .issued)
        #expect(rig.source.stop(taskID: "t-wait") == .issued)
        #expect(rig.source.stop(taskID: "t-done") == .finished)
        #expect(rig.source.stop(taskID: "t-none") == .noSuchTask)
        // 干活 Agent 还没接上:停止发不出去,如实回没接上(不说成已发出)
        rig.setStoppable(false)
        #expect(rig.source.stop(taskID: "t-run") == .notReady)
        #expect(rig.stopped == ["t-run", "t-wait"]) // 已结束的没落到停止那一路
    }

    @Test("一步全文:按卡上的会话记录 id 与调用号读;缺会话记录、调用号不在卡上、读不出都取不到;任务号没有回没有")
    func stepDetailRouting() async throws {
        let rig = Rig()
        rig.answer("j-1", "c-1", text: "工具结果全文", usage: TaskTokenUsage(input: 10, output: 2))
        try rig.apply { script in
            script.dispatch("t-1", instruction: "做")
            script.progress("t-1", "start", journalID: "j-1")
            script.progress("t-1", "step", tool: "look_up", note: "一句话", callID: "c-1")
        }

        let found = await rig.source.stepDetail(taskID: "t-1", callID: "c-1")
        guard case .found(let text, let usage) = found else {
            Issue.record("应取到全文"); return
        }
        #expect(text == "工具结果全文")
        #expect(usage?.input == 10 && usage?.output == 2)
        #expect(rig.detailCalls.count == 1 && rig.detailCalls[0].journalID == "j-1"
            && rig.detailCalls[0].callID == "c-1") // 复用同一对读法,原号原样递进去

        // 卡上没有会话记录 id(旧进度)、调用号不在卡上、任务号没有
        try rig.apply { $0.dispatch("t-2", instruction: "没有会话记录的任务") }
        #expect(await rig.source.stepDetail(taskID: "t-2", callID: "c-1") == .unavailable)
        #expect(await rig.source.stepDetail(taskID: "t-1", callID: "c-9") == .unavailable)
        #expect(await rig.source.stepDetail(taskID: "t-9", callID: "c-1") == .noSuchTask)
    }

    // MARK: - 装配

    @Test("装配:服务清单里是同一个任务服务实例,实现契约的 TaskService")
    func wiring() throws {
        let rig = Rig()
        let wired = PhoneTaskSource.wired(
            ledger: rig.ledger, stop: { _ in true }, stepDetail: { _, _ in nil }, stepUsage: { _, _ in nil })
        let first = wired.services()
        let second = wired.services()
        #expect(first.count == 1 && second.count == 1)
        let service = try #require(first.first as? RemoteTaskService)
        #expect(try #require(second.first as? RemoteTaskService) === wired.service) // 每次起服务端算一遍,拿到的都是同一份
        #expect(first.first is any RegistrableRPCService)
        #expect(first.first is Vela_Remote_V1_TaskService.SimpleServiceProtocol)
        _ = service
    }
}
