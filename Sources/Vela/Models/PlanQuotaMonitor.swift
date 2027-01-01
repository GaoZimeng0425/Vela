import Foundation
import Observation
import Provider

/// 盯着 Coding Plan 的额度(ADR-0041 第 7 条):决策模型用的是 Coding Plan 才查。一轮跑完查一次,平时每 5 分钟查一次
/// (别的工具也在花同一份额度);用完时弹一条系统通知,到重置时间再弹一条。对话窗口顶栏读 `reading`
@MainActor
@Observable
final class PlanQuotaMonitor {
    enum Reading: Equatable {
        case quota(PlanQuota)
        /// 查不到;不拿 0% 充数
        case unavailable
    }

    /// 已经说过「用完了」的一个窗口;记进设置,重启不再说一遍
    private struct Mark: Codable {
        /// 当时说的重置时间;nil = 接口没给
        var resetsAt: Date?
    }

    nonisolated static let prefix = "plan-quota-"
    static let marksKey = "vela.planQuota.usedUp"
    private static let interval = Duration.seconds(300)
    private static let retryInterval = Duration.seconds(60)
    /// 两次报的重置时间差不到这么多,算同一个
    private static let sameReset: TimeInterval = 60

    /// nil = 决策模型用的不是 Coding Plan,或还没查过:不出
    private(set) var reading: Reading?

    @ObservationIgnored private let plan: @MainActor () -> ModelProvider?
    @ObservationIgnored private let fetch: @Sendable (ModelProvider) async -> PlanQuota?
    @ObservationIgnored private let center: any ReminderCenter
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    /// 系统没给通知权限时说在状态浮窗上
    @ObservationIgnored private let sayOnPanel: @MainActor (String) -> Void
    @ObservationIgnored private var round = 0
    @ObservationIgnored private var patrol: Task<Void, Never>?

    init(plan: @escaping @MainActor () -> ModelProvider?, fetch: @escaping @Sendable (ModelProvider) async -> PlanQuota?,
         center: any ReminderCenter, defaults: UserDefaults, now: @escaping () -> Date = Date.init,
         sayOnPanel: @escaping @MainActor (String) -> Void) {
        self.plan = plan
        self.fetch = fetch
        self.center = center
        self.defaults = defaults
        self.now = now
        self.sayOnPanel = sayOnPanel
    }

    static func live(models: ModelAssembly, sayOnPanel: @escaping @MainActor (String) -> Void) -> PlanQuotaMonitor {
        PlanQuotaMonitor(plan: { [runtime = models.runtime] in runtime.config.codingPlan }, fetch: { [keys = models.keys] provider in
            guard let endpoint = provider.endpoint, let key = keys.resolve(endpoint, provider: provider.keyID).key else { return nil }
            return await PlanQuota.fetch(endpoint: endpoint, apiKey: key)
        }, center: SystemReminderCenter(), defaults: .standard, sayOnPanel: sayOnPanel)
    }

    /// 定时查,一直跑到应用退出;没查到的隔 1 分钟再查
    func start() {
        guard patrol == nil else { return }
        patrol = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let failed = self?.reading == .unavailable
                try? await Task.sleep(for: failed ? Self.retryInterval : Self.interval)
            }
        }
    }

    /// 查一次。查的路上又要查(换了模型、又跑完一轮),以后来的为准
    func refresh() async {
        round += 1
        let mine = round
        guard let provider = plan() else {
            reading = nil
            return
        }
        let quota = await fetch(provider)
        guard mine == round else { return }
        let next = quota.map(Reading.quota) ?? .unavailable
        if reading != next { reading = next }
        for window in quota?.windows ?? [] { await remind(window, id: "\(Self.prefix)\(provider.id)-\(window.span.rawValue)") }
    }

    // MARK: 提醒

    private func remind(_ window: PlanQuota.Window, id: String) async {
        let mark = marks[id]
        if window.isUsedUp {
            guard let mark, isSameRun(mark, window) else { return await usedUp(window, id: id) }
            if mark.resetsAt != window.resetsAt {
                marks[id] = Mark(resetsAt: window.resetsAt)
                await schedule(window, id: id)
            }
        } else if let mark {
            marks[id] = nil
            // 到点的那条系统已经弹过;提前恢复的(用了重置卡、升了套餐)、没权限弹的,现在说
            if await center.isAllowed(), let at = mark.resetsAt, at <= now() { return }
            await center.withdraw(prefix: id)
            await tell(Self.recovered(window, id: id, at: nil))
        }
    }

    /// 还是说过的那一次用完,还是重置之后又用完了
    private func isSameRun(_ mark: Mark, _ window: PlanQuota.Window) -> Bool {
        guard let told = mark.resetsAt, told <= now() else { return true }
        return window.resetsAt.map { abs($0.timeIntervalSince(told)) < Self.sameReset } ?? true
    }

    private func usedUp(_ window: PlanQuota.Window, id: String) async {
        marks[id] = Mark(resetsAt: window.resetsAt)
        let when = window.resetsAt.map { "\(PlanQuotaText.clock($0, now: now())) 恢复,到时候再说一声。" } ?? "恢复了再说一声。"
        await tell(Reminder(identifier: id + "-used", title: "\(window.span.title)额度用完了", subtitle: "",
                            body: when + "买了加油包的还能接着用。", category: "", fireAt: nil))
        await schedule(window, id: id)
    }

    /// 恢复的那条交给系统排着:到点弹,Vela 没开着也弹
    private func schedule(_ window: PlanQuota.Window, id: String) async {
        guard let at = window.resetsAt, at > now() else { return await center.withdraw(prefix: id + "-reset") }
        try? await center.replace(prefix: id + "-reset", with: [Self.recovered(window, id: id, at: at)])
    }

    private static func recovered(_ window: PlanQuota.Window, id: String, at: Date?) -> Reminder {
        Reminder(identifier: id + "-reset", title: "\(window.span.title)额度恢复了", subtitle: "", body: "智谱 Coding Plan 可以接着用了。",
                 category: "", fireAt: at)
    }

    private func tell(_ reminder: Reminder) async {
        if await center.isAllowed() { await center.post(reminder) } else { sayOnPanel("\(reminder.title)。\(reminder.body)") }
    }

    private var marks: [String: Mark] {
        get { defaults.data(forKey: Self.marksKey).flatMap { try? JSONDecoder().decode([String: Mark].self, from: $0) } ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.marksKey) }
    }
}

extension PlanQuota.Span {
    var title: String {
        switch self {
        case .fiveHours: "5 小时"
        case .week: "本周"
        }
    }
}
