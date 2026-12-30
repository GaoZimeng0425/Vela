import AgentCore
import Foundation
import Testing
@testable import ScreenContext

/// 用户指的这批的应用(ADR-0051)插进动作目标的次序:元素属主 → 任务目标 → 所指应用 → 最近前台。
/// 所指应用已退出当没有,落到最近前台
@MainActor
@Suite("动作目标认所指应用", .timeLimit(.minutes(1)))
struct PointedTargetTests {
    private let notes = FrontmostApp(pid: 55, localizedName: "备忘录", bundleID: "com.apple.Notes")
    private let slack = FrontmostApp(pid: 66, localizedName: "Slack", bundleID: "com.apple.Slack")
    private let calendar = FrontmostApp(pid: 77, localizedName: "日历", bundleID: "com.apple.iCal")

    /// alive 之外的 pid 一律当已退出
    private func target(recent: FrontmostApp?, pointed: FrontmostApp?) -> ActionTarget {
        let alive = [notes, slack, calendar].reduce(into: [:]) { $0[$1.pid] = $1 }
        return ActionTarget(recent: { recent }, running: { alive[$0] }, pointed: { pointed })
    }

    @Test("没有任务目标:所指应用优先于最近前台")
    func pointedBeatsRecent() {
        #expect(target(recent: slack, pointed: notes).resolve().app == notes)
    }

    @Test("有任务目标:仍以任务目标为准,所指应用不看")
    func taskTargetStillWins() async {
        let task = TaskTarget()
        task.note(pid: calendar.pid, name: "日历")
        let resolution = await TaskTarget.$current.withValue(task) {
            target(recent: slack, pointed: notes).resolve()
        }
        #expect(resolution.app == calendar)
    }

    @Test("带 owner(元素属主):owner 仍最优先")
    func ownerStillWins() {
        #expect(target(recent: slack, pointed: notes).resolve(owner: calendar.pid).app == calendar)
    }

    @Test("所指应用已退出:当没有,落到最近前台")
    func exitedPointedFallsToRecent() {
        let target = ActionTarget(recent: { slack }, running: { _ in nil }, pointed: { notes })
        #expect(target.resolve().app == slack)
    }

    @Test("没有钉着的批:与从前一致,看最近前台")
    func noPointedUsesRecent() {
        #expect(target(recent: slack, pointed: nil).resolve().app == slack)
    }

    // MARK: - 落点解析不走重找(ADR-0057 决定 3)

    /// 「重找就有不同属主」的探针:operationalElement 若被调,属主会变成 refound.pid,断言立刻红
    private struct RefoundSpy: ElementResolving {
        let normal: (any UIElementHandle)?
        let refound: (any UIElementHandle)?
        func element(for ref: String) -> (any UIElementHandle)? { normal }
        func operationalElement(for ref: String) -> (any UIElementHandle)? { refound }
    }

    /// 死句柄也带属主 pid 的替身(重找与否只差 pid)
    private struct Owned: UIElementHandle {
        let pid: pid_t
        var summary = "button「x」"
        var isTextInput = false
        var refoundByFingerprint = false
        var ownerPID: pid_t? { pid }
        func currentFrame() -> CGRect? { nil } // 故意死:证明属主解析不看活不活
        func press() -> PressOutcome { .unsupported }
        func focus() -> Bool { false }
    }

    @Test("ActionTarget.resolve(for:) 用 element(for:):死句柄的属主 pid 还在,不冒重找的 AX 预算")
    func landingResolvesWithoutRefind() {
        let spy = RefoundSpy(normal: Owned(pid: 111), refound: Owned(pid: 222, refoundByFingerprint: true))
        let live = FrontmostApp(pid: 111, localizedName: "甲", bundleID: "com.example.a")
        let target = ActionTarget(recent: { nil }, running: { $0 == 111 ? live : nil })
        let landing = target.resolve(for: ToolCall(name: "click", args: ["ref": "e1"]), elements: spy)
        #expect(landing.app?.pid == 111) // element(for:) 的属主;走了 operationalElement 会是 222
    }
}
