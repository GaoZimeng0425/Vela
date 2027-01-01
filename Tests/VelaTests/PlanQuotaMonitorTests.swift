import Foundation
import Provider
import Testing
@testable import Vela

/// 额度用完与恢复各说一次:不重说、不漏说
@MainActor
@Suite("Coding Plan 额度的提醒", .timeLimit(.minutes(5)))
struct PlanQuotaMonitorTests {
    private final class Plan: @unchecked Sendable {
        var percent: Int?
        var resetsAt: Date?
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var provider: ModelProvider? = ModelProvider(id: "p", name: "套餐", address: "https://open.bigmodel.cn/api/coding/paas/v4", models: [])
        var spoken: [String] = []
    }

    private let plan = Plan()
    private let center = FakeReminderCenter()
    private let store = TempDefaults()

    private func monitor() -> PlanQuotaMonitor {
        PlanQuotaMonitor(plan: { [plan] in plan.provider }, fetch: { [plan] _ in
            plan.percent.map { PlanQuota(windows: [.init(span: .fiveHours, usedPercent: $0, resetsAt: plan.resetsAt)]) }
        }, center: center, defaults: store.defaults, now: { [plan] in plan.now }) { [plan] in plan.spoken.append($0) }
    }

    private func check(_ percent: Int?, resetsIn seconds: TimeInterval? = nil, with monitor: PlanQuotaMonitor) async {
        plan.percent = percent
        plan.resetsAt = seconds.map { plan.now.addingTimeInterval($0) }
        await monitor.refresh()
    }

    private var titles: [String] { center.posted.map(\.title) }

    @Test("用完只说一次,重启也不重说;恢复的那条排在重置时间,到点后不再补一条")
    func usedUpThenReset() async {
        let first = monitor()
        await check(99, resetsIn: 3_600, with: first)
        #expect(titles.isEmpty && center.waitingIDs.isEmpty)
        await check(100, resetsIn: 3_600, with: first)
        await first.refresh()
        #expect(titles == ["5 小时额度用完了"])
        #expect(center.waiting("plan-quota-p-fiveHours-reset")?.fireAt == plan.resetsAt)

        let relaunched = monitor()
        await relaunched.refresh()
        #expect(titles.count == 1)
        plan.now += 3_700
        await check(0, with: relaunched)
        #expect(titles.count == 1)
        await check(100, resetsIn: 18_000, with: relaunched)
        #expect(titles == ["5 小时额度用完了", "5 小时额度用完了"])
    }

    @Test("重置之后没查到就又用完了:照样再说一次;刚到点接口还没翻篇的不算")
    func usedUpAgain() async {
        let monitor = monitor()
        await check(100, resetsIn: 60, with: monitor)
        plan.now += 61
        await monitor.refresh()
        #expect(titles.count == 1)
        await check(100, resetsIn: 18_000, with: monitor)
        #expect(titles.count == 2)
    }

    @Test("提前恢复(用了重置卡):撤掉排着的,当场说")
    func earlyReset() async {
        let monitor = monitor()
        await check(100, resetsIn: 3_600, with: monitor)
        await check(3, resetsIn: 18_000, with: monitor)
        #expect(titles == ["5 小时额度用完了", "5 小时额度恢复了"] && center.waitingIDs.isEmpty)
    }

    @Test("没有通知权限:用完与恢复都说在浮窗上")
    func noPermission() async {
        center.status = .denied
        let monitor = monitor()
        await check(100, resetsIn: 60, with: monitor)
        plan.now += 61
        await check(0, with: monitor)
        #expect(center.posted.isEmpty && plan.spoken.count == 2)
    }

    @Test("查不到写查不到,不提醒;换成别家的模型就不出")
    func reading() async {
        let monitor = monitor()
        await check(nil, with: monitor)
        #expect(monitor.reading == .unavailable && titles.isEmpty)
        plan.provider = nil
        await monitor.refresh()
        #expect(monitor.reading == nil)
    }
}
