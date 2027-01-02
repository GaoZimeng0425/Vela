import EventCore
import Foundation
import Session

/// 定时入口(ADR-0024 4.10 第 3 条;事件源,ADR-0015 第 1 条):按入口配置里的时间表到点发 `schedule.<名>`。
///
/// 到点、睡眠醒来、系统时钟或时区变了、配置变了,都做同一件事——看一遍(`refresh`):
/// 每项取「不晚于现在的最近一个点」,这个点还没处理过(晚于状态文件里第一次见到与最近处理的点)就:
/// - 晚了不到 6 小时:发出(晚过 1 分钟的标补发:`late = true`,标题加「(补发)」);
/// - 晚了超过 6 小时:不补,记为已处理,交 `onMissed` 在消息列表加一行提示;内置的梦境不设这个限(ADR-0068)。
/// 中间错过的更早的点不补(2026-12-14 拍板:只补最近一次)。然后把定时器拨到所有项里最早的下一个点。
///
/// 事件 id = `<名>@<点的 UTC 时刻>`:hub 按(来源, id)去重,同一个点无论看几遍、重启几次都只进一条。
/// hub 收下或说重复都记已处理;拒收(日志库写不进等)不记,按项退避重试:60 秒、120 秒、240 秒……,
/// 但不晚于这一项的下一个点(到那时最近的点已经换了,退避从头算);收下或重复后复位。
/// 拒收的日志同一项同一个点只记第一次。重试记录每一遍重建,只留这一遍真被拒的项。
/// 已知限制:日志库持续写不进时,hub 每次拒收都会经问题通道报一条 .error,按退避节奏重复出现(不在这里去重)。
/// 状态文件里「已处理到」比现在晚出 6 小时以上(系统时间被往回拨过):当这一项刚第一次见到,重新起算,记日志。
/// 事件正文带这一项的固定任务说明(instruction):先问主 Agent 时它是主 Agent 读到的「这件事要做什么」,
/// 直通时适配器拿它当任务说明(4.10 第 6 条),不必回头查配置——配置在这之后改了也对得上当时的那一次。
@MainActor
final class ScheduleSource {
    /// 错过多久之内还补
    static let grace: TimeInterval = 6 * 3600
    /// 晚过多久算补发(定时器本身的毫秒级延迟不算)
    static let lateAfter: TimeInterval = 60
    /// hub 拒收后第一次多久重试(之后每次翻倍)
    static let retryAfter: TimeInterval = 60

    /// 一项被拒收后的重试:哪个点、下次等多久、什么时候重试
    private struct Retry {
        let slot: Date
        let wait: TimeInterval
        let at: Date
    }

    /// 错过太久没补的一次
    struct Missed: Equatable {
        let trigger: ScheduleTrigger
        let slot: Date
    }

    private let state: ScheduleState
    private let calendar: Calendar
    private let now: @MainActor () -> Date
    private let timer: ScheduleTimer
    private let deliver: @MainActor (SourceEvent) async -> IntakeOutcome
    private let onMissed: @MainActor (Missed) -> Void
    /// 看完一遍之后调:各项处理到哪了、下次什么时候可能变了
    var onEvaluated: (@MainActor () -> Void)?
    private var items: [ScheduleTrigger] = []
    /// 看一遍排成一串,前一遍没完后一遍不开始
    private var tail: Task<Void, Never>?
    /// 各项的拒收重试(按名字)
    private var retries: [String: Retry] = [:]

    /// deliver:交给 hub(组装根传 `{ await hub.submit($0, from: TriggerConfig.scheduleEntry) }`)
    init(state: ScheduleState, calendar: Calendar = .autoupdatingCurrent, now: @escaping @MainActor () -> Date = Date.init,
         timer: ScheduleTimer, deliver: @escaping @MainActor (SourceEvent) async -> IntakeOutcome,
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
    func update(_ schedules: [ScheduleTrigger], keepingUnlisted: Bool = false) -> Task<Void, Never> {
        items = schedules.filter { !$0.paused }
        state.sync(schedules, now: now(), keepingUnlisted: keepingUnlisted)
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

    /// 各项处理到哪了
    var history: [String: ScheduleHistory] { state.history }

    /// 一次性的处理过就完了:换了时区那个时刻又到了也不再响
    private func isSpent(_ item: ScheduleTrigger) -> Bool {
        item.spec.isOnce && state.history[item.name]?.lastFired != nil
    }

    /// 停:撤掉定时器,之后不再看
    func stop() {
        items = []
        timer.arm(at: nil) {}
    }

    private func evaluate() async {
        let time = now()
        // 每一遍重建:只留这一遍真被拒的项,没走到交 hub 的(错过太久、状态重置、换了时间表)不留过时的重试
        var stillRefused: [String: Retry] = [:]
        var handedAny = false
        for item in items {
            // 前面几项交 hub 时配置可能换了:每项开头与交出后都核对它仍在当前配置里
            guard items.contains(item), !isSpent(item) else { continue }
            if state.forgetIfAhead(item.name, now: time, by: Self.grace) {
                DebugLog.write("定时 \(item.name) 的状态比现在晚 6 小时以上(系统时间被往回拨过?),从现在重新起算")
            }
            guard let slot = item.spec.latestSlot(atOrBefore: time, calendar: calendar),
                  let handled = state.handledThrough(item.name), slot > handled else { continue }
            let delay = time.timeIntervalSince(slot)
            if delay > Self.grace, !item.isBuiltin {
                state.markHandled(item.name, slot: slot, rang: false)
                onMissed(Missed(trigger: item, slot: slot))
                continue
            }
            // 退避独立:这一项还在等自己的重试时刻(同一个点),别的项到点叫醒的这一遍不提前重交
            if let pending = retries[item.name], pending.slot == slot, pending.at > time {
                stillRefused[item.name] = pending
                continue
            }
            handedAny = true
            let outcome = await deliver(Self.event(item, slot: slot, late: delay > Self.lateAfter, calendar: calendar))
            guard items.contains(item) else { continue }
            switch outcome {
            case .recorded, .duplicate:
                state.markHandled(item.name, slot: slot, rang: true)
            case .refused:
                let previous = retries[item.name].flatMap { $0.slot == slot ? $0 : nil }
                if previous == nil {
                    DebugLog.write("定时 \(item.name) 的 \(ISO8601DateFormatter().string(from: slot)) 那次没交进事件日志,稍后重试")
                }
                // 重试时刻按交完后的时刻算(交 hub 可能花了时间)
                let after = now()
                stillRefused[item.name] = Self.nextRetry(previous: previous, slot: slot, now: after,
                                                         nextSlot: item.spec.nextSlot(after: after, calendar: calendar))
            }
        }
        retries = stillRefused
        // 下一个点按本遍开始的时刻算:交付期间越过的点(已不晚于现在)让闹钟立即再看一遍,照样补发
        let nextSlot = items.filter { !isSpent($0) }.compactMap { $0.spec.nextSlot(after: time, calendar: calendar) }.min()
        var next = ([nextSlot].compactMap { $0 } + stillRefused.values.map(\.at)).min()
        // 防线(正常不可达,只防 nextSlot 算错):闹钟不晚于本遍开始、这一遍又什么都没交出去——再看也还是这样,
        // 立即到点会空转;拨到一分钟后
        if let at = next, at <= time, !handedAny {
            DebugLog.write("定时算出的下一次(\(ISO8601DateFormatter().string(from: at)))不晚于现在、这一遍却没交出任何点:"
                + "正常不会发生,多半是下一个点算错了;一分钟后再看")
            next = now().addingTimeInterval(Self.retryAfter)
        }
        timer.arm(at: next) { [weak self] in self?.refresh() }
        onEvaluated?()
    }

    /// 拒收后的下一次重试(纯函数):同一个点接着翻倍等,换了点从 60 秒起;不晚于这一项的下一个点
    private static func nextRetry(previous: Retry?, slot: Date, now: Date, nextSlot: Date?) -> Retry {
        let wait = previous.map { $0.wait * 2 } ?? retryAfter
        var at = now.addingTimeInterval(wait)
        if let nextSlot { at = min(at, nextSlot) }
        return Retry(slot: slot, wait: wait, at: at)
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
