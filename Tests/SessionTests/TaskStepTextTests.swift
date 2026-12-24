import AgentCore
import Foundation
import Testing
@testable import Session

/// 任务卡上一步的说法:动作名 + 说明,没成才写结果
@Suite("任务卡一步的说法", .timeLimit(.minutes(1)))
struct TaskStepTextTests {
    typealias Step = ChatFeed.TaskEntry.Step

    @Test("成了的:写说明,不写「退出码 0」;没成的:另写原因")
    func newSteps() {
        let ok = Step(tool: "run_script", note: "退出码 0", callID: "c", detail: "列出桌面", state: .ok)
        #expect(ok.action == "终端" && ok.explanation == "列出桌面" && ok.reason == nil)
        let failed = Step(tool: "run_script", note: "退出码 2:没有这个目录", callID: "c", detail: "ls /nope", state: .failed)
        #expect(failed.explanation == "ls /nope" && failed.reason == "退出码 2:没有这个目录")
        let running = Step(tool: "open_app", note: "", callID: "c", detail: "备忘录", state: .running)
        #expect(running.line == "打开应用 备忘录" && running.reason == nil)
    }

    @Test("没有说明的:旧记录拿那句结果当说明(「退出码 0」不算);都没有就只剩动作名,认不出的工具用工具名")
    func withoutDetail() {
        #expect(Step(tool: "click", note: "已点击「新建」").line == "点击 已点击「新建」")
        #expect(Step(tool: "run_script", note: "退出码 0").line == "终端")
        #expect(Step(tool: "click", note: "", detail: "", state: .running).line == "点击")
        #expect(Step(tool: "mcp__pulse__list", note: "", detail: "", state: .running).line == "调用工具 pulse / list")
        let failed = Step(tool: "click", note: "失败:找不到", state: .failed)
        #expect(failed.line == "点击" && failed.reason == "失败:找不到")
    }

    @Test("走到哪了:没跑就被拦下的、没找到东西的,与失败、成了分得开;「无结果」不当说明写")
    func phases() {
        func phase(_ note: String, _ state: Step.State) -> ToolPhase { Step(tool: "run_script", note: note, state: state).phase }
        #expect(phase("", .running) == .running && phase("退出码 0", .ok) == .done && phase("无结果", .ok) == .noMatch)
        #expect(phase("退出码 1:没有权限", .failed) == .failed && phase("未执行:命令太长", .failed) == .refused)
        #expect(Step(tool: "run_script", note: "无结果").line == "终端")
    }

    @Test("当前这一步:在跑的那一步;两步之间是刚走完的那一步;任务结束就没有")
    func currentStep() {
        let done = Step(tool: "look", note: "看到了", detail: "标题", state: .ok)
        let live = Step(tool: "click", note: "", detail: "", state: .running)
        func entry(_ steps: [Step], _ stage: ChatFeed.TaskEntry.Stage) -> ChatFeed.TaskEntry {
            .init(taskID: "t", kind: "desktop", instruction: "x", stage: stage, steps: steps)
        }
        #expect(entry([live, done], .running).currentStep == live)
        #expect(entry([done], .awaitingApproval).currentStep == done)
        #expect(entry([], .running).currentStep == nil)
        #expect(entry([done], .completed).currentStep == nil)
    }
}
