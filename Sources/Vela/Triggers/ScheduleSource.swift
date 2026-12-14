import EventCore
import Foundation

/// 定时入口(ADR-0024 4.10 第 3 条;事件源,ADR-0015 第 1 条):按入口配置里的时间表到点发 `schedule.<名>`。
///
/// 到点、睡眠醒来、系统时钟或时区变了、配置变了,都做同一件事——看一遍(`refresh`):
/// 每项取「不晚于现在的最近一个点」,这个点还没处理过(晚于状态文件里第一次见到与最近处理的点)就:
/// - 晚了不到 6 小时:发出(晚过 1 分钟的标补发:`late = true`,标题加「(补发)」);
/// - 晚了超过 6 小时:不补,记为已处理,交 `onMissed` 在消息列表加一行提示。
/// 中间错过的更早的点不补(2026-12-14 拍板:只补最近一次)。然后把定时器拨到所有项里最早的下一个点。
///
/// 事件 id = `<名>@<点的 UTC 时刻>`:hub 按(来源, id)去重,同一个点无论看几遍、重启几次都只进一条。
/// hub 没收下(日志库写不进)不记已处理;下一次看时它若仍是最近的点就再发一次。
/// 事件正文带这一项的固定任务说明(instruction):先问主 Agent 时它是主 Agent 读到的「这件事要做什么」,
/// 直通时适配器拿它当任务说明(4.10 第 6 条),不必回头查配置——配置在这之后改了也对得上当时的那一次。
@MainActor
final class ScheduleSource {
    /// 错过多久之内还补
    static let grace: TimeInterval = 6 * 3600
    /// 晚过多久算补发(定时器本身的毫秒级延迟不算)
    static let lateAfter: TimeInterval = 60

    /// 错过太久没补的一次
    struct Missed: Equatable {
        let trigger: ScheduleTrigger
        let slot: Date
    }

    private let state: ScheduleState
    private let calendar: Calendar
    private let now: @MainActor () -> Date
    private let timer: ScheduleTimer
    private let deliver: @MainActor (SourceEvent) async -> Bool
    private let onMissed: @MainActor (Missed) -> Void
    private var items: [ScheduleTrigger] = []
    /// 看一遍排成一串,前一遍没完后一遍不开始
    private var tail: Task<Void, Never>?

    /// deliver:交给 hub,收下返回 true(组装根传 `{ await hub.receive($0, from: TriggerConfig.scheduleEntry) != nil }`)
    init(state: ScheduleState, calendar: Calendar = .autoupdatingCurrent, now: @escaping @MainActor () -> Date = Date.init,
         timer: ScheduleTimer, deliver: @escaping @MainActor (SourceEvent) async -> Bool,
         onMissed: @escaping @MainActor (Missed) -> Void) {
        self.state = state
        self.calendar = calendar
        self.now = now
        self.timer = timer
        self.deliver = deliver
        self.onMissed = onMissed
    }

    /// 换配置(启动与 triggers.json 变了):对一遍状态,再看一遍
    @discardableResult
    func update(_ schedules: [ScheduleTrigger]) -> Task<Void, Never> {
        items = schedules
        state.sync(schedules, now: now())
        return refresh()
    }

    /// 看一遍(到点、醒来、时钟或时区变了);返回这一遍的任务,测试可以等它
    @discardableResult
    func refresh() -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.evaluate()
        }
        tail = task
        return task
    }

    /// 停:撤掉定时器,之后不再看
    func stop() {
        items = []
        timer.arm(at: nil) {}
    }

    private func evaluate() async {
        let time = now()
        for item in items {
            guard let slot = item.spec.latestSlot(atOrBefore: time, calendar: calendar),
                  let handled = state.handledThrough(item.name), slot > handled else { continue }
            let delay = time.timeIntervalSince(slot)
            if delay > Self.grace {
                state.markHandled(item.name, slot: slot)
                onMissed(Missed(trigger: item, slot: slot))
                continue
            }
            if await deliver(Self.event(item, slot: slot, late: delay > Self.lateAfter, calendar: calendar)) {
                state.markHandled(item.name, slot: slot)
            }
        }
        let next = items.compactMap { $0.spec.nextSlot(after: time, calendar: calendar) }.min()
        timer.arm(at: next) { [weak self] in self?.refresh() }
    }

    /// 一个点的事件
    static func event(_ item: ScheduleTrigger, slot: Date, late: Bool, calendar: Calendar) -> SourceEvent {
        let utc = ISO8601DateFormatter()
        let local = ISO8601DateFormatter()
        local.timeZone = calendar.timeZone
        let title = item.title ?? item.name
        return SourceEvent(
            id: "\(item.name)@\(utc.string(from: slot))", type: item.eventType,
            summary: late ? "\(title)(补发)" : title,
            body: .object([
                "name": .string(item.name),
                "instruction": .string(item.instruction),
                "scheduledAt": .string(local.string(from: slot)),
                "late": .bool(late),
            ]),
            occurredAt: slot.timeIntervalSince1970)
    }
}
