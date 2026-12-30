import Foundation
import Session

/// 日程这一摊的组装(ADR-0055):读系统日历、晨报、主 Agent 的日程工具(看的两个、写的三个)。接线的细节都在这里,`AppEnvironment` 只拿成品
@MainActor
enum CalendarAssembly {
    struct Parts {
        let settings: CalendarSettingsModel
        /// 看某几天有什么、找空档
        let tools: CalendarTools
        /// 建、改、取消
        let writes: CalendarWriteTools
        let brief: MorningBrief
    }

    /// - Parameter userInputs: 这一轮读进账的用户的话(写的三个只认它;与 `TodoTools.userInputs` 同一个来源)
    static func make(todos: any TodoStoring, notifications: any ReminderCenter, userInputs: @escaping @MainActor @Sendable () -> [TurnUserInput],
                     defaults: UserDefaults = .standard, timer: any ScheduleTimer = WallClockTimer()) -> Parts {
        let store = EventKitCalendarStore()
        let settings = CalendarSettingsModel(store: store, notifications: notifications, defaults: defaults)
        let tools = CalendarTools(store: store, gate: settings.gate)
        let writes = CalendarWriteTools(store: store, gate: settings.gate, userInputs: userInputs)
        // 晨报要的日程从用户勾选的那几个日历里取,读不了就是空
        let brief = MorningBrief(
            events: { from, to in
                guard settings.canRead else { return [] }
                return (try? await store.events(from: from, to: to, calendarIDs: settings.selectedCalendarIDs)) ?? []
            },
            todos: todos, center: notifications, defaults: defaults, timer: timer,
            isEnabled: { settings.briefEnabled }, time: { settings.briefTimeParts })
        settings.onChange = { Task { await brief.refresh() } }
        return Parts(settings: settings, tools: tools, writes: writes, brief: brief)
    }
}
