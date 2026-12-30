import Foundation
import Testing
@testable import TaskBoard

/// 步骤行:开始就有一行,结束原地改状态;旧事件照样能重放
@Suite("任务卡的步骤行", .timeLimit(.minutes(5)))
struct TaskStepProgressTests {
    private func running(_ taskID: String = "t1") -> EventScript {
        var script = EventScript()
        script.dispatch(taskID)
        script.progress(taskID, "start")
        return script
    }

    private func card(_ script: EventScript, _ taskID: String = "t1") throws -> TaskCard {
        let ledger = TaskLedger()
        #expect(ledger.replay(script.events).isEmpty)
        return try #require(ledger.card(taskID: taskID))
    }

    @Test("一步开始:卡上就有这一行,标着进行中;结束:同一行改状态,行数不变,行号与时刻还是开始那条的")
    func startThenFinishInPlace() throws {
        var script = running()
        script.step("t1", "stepStart", tool: "run_script", callID: "c1", detail: "列出桌面")
        let begun = try card(script)
        #expect(begun.steps == [TaskStep(seq: 3, tool: "run_script", note: "", at: 1003, callID: "c1", detail: "列出桌面", state: .running)])
        #expect(begun.lastEventSeq == 3)
        script.step("t1", "step", tool: "run_script", callID: "c1", detail: "列出桌面", note: "退出码 0", ok: true)
        let done = try card(script)
        #expect(done.steps == [TaskStep(seq: 3, tool: "run_script", note: "退出码 0", at: 1003, callID: "c1", detail: "列出桌面", state: .ok)])
        // 一步只记一笔经手(走完时),卡的序号每条事件都往前走
        #expect(done.handlings.filter { $0.action == .stepped }.map(\.seq) == [4])
        #expect(done.lastEventSeq == 4)
    }

    @Test("同时跑的两步各改各的;没开始过的一步(被循环拦下)结束时补一行失败")
    func concurrentAndRefused() throws {
        var script = running()
        script.step("t1", "stepStart", tool: "look", callID: "c1", detail: "标题")
        script.step("t1", "stepStart", tool: "list_apps", callID: "c2")
        script.step("t1", "step", tool: "list_apps", callID: "c2", note: "3 个应用", ok: true)
        script.step("t1", "step", tool: "click", callID: "c3", note: "未执行:一步只做一个动作", ok: false)
        let steps = try card(script).steps
        try #require(steps.map(\.callID) == ["c1", "c2", "c3"])
        #expect(steps.map(\.state) == [.running, .ok, .failed])
        #expect(steps[2].note == "未执行:一步只做一个动作")
    }

    @Test("调用 id 入库时被抹成同一个占位符(特别长的会):同时跑的两步仍各改各的,不留一行永远在转")
    func sameCallIDAfterRedaction() throws {
        var script = running()
        script.step("t1", "stepStart", tool: "look", callID: "[已抹除]", detail: "标题")
        script.step("t1", "stepStart", tool: "look", callID: "[已抹除]", detail: "正文")
        script.step("t1", "step", tool: "look", callID: "[已抹除]", detail: "标题", note: "看不清", ok: false)
        script.step("t1", "step", tool: "look", callID: "[已抹除]", detail: "正文", note: "好", ok: true)
        let steps = try card(script).steps
        #expect(steps.map(\.detail) == ["标题", "正文"])
        #expect(steps.map(\.state) == [.failed, .ok] && steps.map(\.note) == ["看不清", "好"])
    }

    @Test("任务收尾时还在跑的一步:改成失败并写原因,不留一行永远在转", arguments: [
        ("approvalDenied", "放行被拒"), ("stopped", "已停止"), ("processRestart", "进程重启,没做完"), ("error", "没做完"),
    ])
    func leftoverStepIsSettled(reason: String, note: String) throws {
        var script = running()
        script.step("t1", "stepStart", tool: "run_script", callID: "c1", detail: "rm x")
        script.failed("t1", reason: reason)
        let step = try #require(try card(script).steps.first)
        #expect(step.state == .failed && step.note == note && step.detail == "rm x")
    }

    @Test("旧事件没有新字段:照旧各占一行;成没成按那句话认,说明为空")
    func legacyEvents() throws {
        var script = running()
        script.progress("t1", "step", tool: "run_script", note: "退出码 0")
        script.progress("t1", "step", tool: "run_script", note: "退出码 2")
        script.progress("t1", "step", tool: "click", note: "失败:找不到")
        script.progress("t1", "step", tool: "open_app", note: "已打开备忘录")
        let steps = try card(script).steps
        #expect(steps.map(\.state) == [.ok, .failed, .failed, .ok])
        #expect(steps.allSatisfy { $0.detail == nil })
        #expect(steps.map(\.seq) == [3, 4, 5, 6])
    }

    @Test("开始那条没有工具名、任务已经结束:跳过,不改卡")
    func rejects() throws {
        var script = running()
        script.step("t1", "stepStart", tool: "", callID: "c1")
        script.completed("t1")
        script.step("t1", "stepStart", tool: "look", callID: "c2")
        let ledger = TaskLedger()
        #expect(ledger.replay(script.events).map(\.seq) == [3, 5])
        #expect(ledger.card(taskID: "t1")?.steps.isEmpty == true)
    }
}
