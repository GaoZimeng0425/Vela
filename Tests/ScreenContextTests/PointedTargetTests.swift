import AgentCore
import Foundation
import Testing
@testable import ScreenContext

/// 用户指的这批的应用(ADR-0051)插进动作目标的次序:元素属主 → 任务目标 → 所指应用 → 最近前台。
/// 所指应用已退出当没有,落到最近前台
@MainActor
@Suite("动作目标认所指应用", .timeLimit(.minutes(5)))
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
}
