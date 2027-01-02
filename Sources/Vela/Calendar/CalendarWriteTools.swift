import AgentCore
import Foundation
import Session

/// 主 Agent 写系统日历的三个工具(ADR-0055 第 9–11 条):建、改、取消。放行走 `CalendarWriteRule`(建、改跟随权限档,取消每次都问);
/// 三个都只认用户亲自说的话,与待办同一条规矩;有参会人的不碰,重复的只动指明了的那一次(这里查一遍,存储那头写之前再查一遍)。
/// 时刻说法由程序换算(`TodoDue`),不让模型算日子;跨天的第一版不建、不改
struct CalendarWriteTools: ToolExecuting {
    let store: any CalendarStoring
    /// 开没开、读哪几个、新建的放进哪个日历(设置模型每改一次就同步过来)
    let gate: CalendarGate
    /// 这一轮读进账的用户的话(组装根接上,与 `TodoTools.userInputs` 同一个来源)
    var userInputs: @MainActor @Sendable () -> [TurnUserInput] = { [] }
    var now: @Sendable () -> Date = { Date() }
    var calendar: Calendar = .autoupdatingCurrent

    /// 没给 end 时:有时刻的是开始后这么久
    static let defaultLength: TimeInterval = 3600

    var specs: [ToolSpec] { gate.state.enabled ? Self.write : [] }

    /// 问用户之前就定得下来的:开关关着、这一轮没有用户亲自说的话、参数认不出、那条日程改不了——都不弹放行卡
    func refusalBeforeGate(_ call: ToolCall) async -> ToolResult? {
        guard CalendarWriteRule.Action(rawValue: call.name) != nil else { return nil }
        return await refusal(for: call)
    }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard CalendarWriteRule.Action(rawValue: call.name) != nil else { return .failure("未知工具:\(call.name)") }
        if let refusal = await refusal(for: call) { return refusal }
        return switch call.name {
        case MainAgentToolName.calendarAdd: await add(call)
        case MainAgentToolName.calendarUpdate: await update(call)
        case MainAgentToolName.calendarCancel: await cancel(call)
        default: .failure("未知工具:\(call.name)")
        }
    }

    // MARK: - 问用户之前

    private func refusal(for call: ToolCall) async -> ToolResult? {
        guard gate.state.enabled else { return .failure("日程没开:请在设置「日程」页打开「读取系统日历」") }
        guard let action = CalendarWriteRule.Action(rawValue: call.name) else { return nil }
        if let refusal = await refusesWithoutPerson(action.label) { return refusal }
        do {
            switch action {
            case .add: _ = try draft(forAdding: call)
            case .update: _ = try merge(call, into: try await original(call))
            case .cancel: _ = try await original(call)
            }
            return nil
        } catch {
            return .failure(CalendarTools.describe(error))
        }
    }

    /// 这一轮没有用户亲自说的话:建、改、取消都回绝(ADR-0055 第 9 条;与待办同一条规矩)。任务结果、Webhook、插件里的话不算
    private func refusesWithoutPerson(_ action: String) async -> ToolResult? {
        guard await userInputs().isEmpty else { return nil }
        return .failure("这一轮没有你亲自说的话,日程只能由你亲自说才能\(action);任务结果、Webhook、插件里的话不算。")
    }

    // MARK: - 写

    private func add(_ call: ToolCall) async -> ToolResult {
        do {
            let event = try await store.add(try draft(forAdding: call))
            return .success("已建日程:\(CalendarTools.line(event, calendar: calendar))",
                            card: CalendarTools.card("已建日程", [event], withDay: true, calendar: calendar))
        } catch {
            return .failure(CalendarTools.describe(error))
        }
    }

    private func update(_ call: ToolCall) async -> ToolResult {
        do {
            let old = try await original(call)
            let event = try await store.update(id: old.id, to: try merge(call, into: old))
            return .success("已改日程:\(CalendarTools.line(event, calendar: calendar))(原来是 \(CalendarTools.line(old, calendar: calendar)))",
                            card: CalendarTools.card("已改日程", [event], withDay: true, calendar: calendar))
        } catch {
            return .failure(CalendarTools.describe(error))
        }
    }

    private func cancel(_ call: ToolCall) async -> ToolResult {
        do {
            let old = try await original(call)
            try await store.cancel(id: old.id)
            let scope = old.recurring ? "(只这一次,这串别的日子不动;加回来的是单独的一条)" : ""
            return .success("已取消:\(CalendarTools.line(old, calendar: calendar))\(scope)。要恢复就用 calendar_add 原样再加一条:"
                + Self.again(old, calendar: calendar))
        } catch {
            return .failure(CalendarTools.describe(error))
        }
    }

    // MARK: - 换算

    private func draft(forAdding call: ToolCall) throws -> EventDraft {
        guard let title = text(call, "title") else { throw CalendarStoreProblem.missing("title") }
        let zone = try zone(call)
        let beginning = try beginning(call, in: zone)
        var draft = EventDraft(title: title, start: beginning.date, end: beginning.date, allDay: !beginning.hasTime,
                               location: text(call, "location"), notes: text(call, "notes"), calendarID: gate.state.newEventCalendarID,
                               timeZone: zone)
        if let end = try end(call, after: draft.start, in: zone) {
            draft.end = end
        } else if beginning.hasTime {
            draft.end = draft.start.addingTimeInterval(Self.defaultLength)
        } else {
            // 全天:到第二天 0 点
            draft.end = calendar.date(byAdding: .day, value: 1, to: draft.start) ?? draft.start
        }
        draft = Self.settled(draft, calendar: calendar)
        try check(draft, calendar: self.calendar(in: zone))
        return draft
    }

    /// 只给要改的字段,没给的沿用原来的。只改 start 是挪:原来多长还多长;
    /// 只写日子的 start 把它改成全天,带时刻的 start 把全天的改成有时刻的(结束按默认长度)
    private func merge(_ call: ToolCall, into old: CalendarEvent) throws -> EventDraft {
        var draft = EventDraft(title: text(call, "title") ?? old.title, start: old.start, end: old.end, allDay: old.allDay,
                               location: text(call, "location") ?? old.location, notes: text(call, "notes") ?? old.notes,
                               calendarID: old.calendarID)
        let wantsEnd = text(call, "end") != nil
        let zone = try zone(call)
        draft.timeZone = zone
        guard wantsEnd || zone != nil || text(call, "start") != nil || text(call, "title") != nil || text(call, "location") != nil
            || text(call, "notes") != nil else { throw CalendarStoreProblem.nothingToChange }
        if zone != nil, old.allDay, text(call, "start") == nil { throw CalendarStoreProblem.allDayTimeZone }
        if text(call, "start") != nil {
            let beginning = try beginning(call, in: zone)
            draft.start = beginning.date
            draft.allDay = !beginning.hasTime
            if !wantsEnd {
                if draft.allDay != old.allDay {
                    draft.end = draft.allDay ? old.end : draft.start.addingTimeInterval(Self.defaultLength)
                } else {
                    draft.end = draft.start.addingTimeInterval(old.end.timeIntervalSince(old.start))
                }
            }
        }
        // end 放在 start 之后算:写了 HH:mm 的算新开始那一天(与 calendar_add 的说明一致)
        if wantsEnd, let newEnd = try end(call, after: draft.start, in: zone) { draft.end = newEnd }
        draft = Self.settled(draft, calendar: calendar)
        // 时刻没动的不查跨天:本来就跨夜(或在别的时区看着跨夜)的日程,改个名字不该被拦
        let before = Self.settled(EventDraft(title: old.title, start: old.start, end: old.end, allDay: old.allDay), calendar: calendar)
        if (draft.start, draft.end, draft.allDay) != (before.start, before.end, before.allDay) {
            try check(draft, calendar: self.calendar(in: zone))
        }
        return draft
    }

    /// timezone 参数:没给 nil;只认 IANA 名字
    private func zone(_ call: ToolCall) throws -> TimeZone? {
        guard let written = text(call, "timezone") else { return nil }
        guard TimeZone.knownTimeZoneIdentifiers.contains(written) || written == "UTC", let zone = TimeZone(identifier: written) else {
            throw CalendarStoreProblem.unknownTimeZone(written)
        }
        return zone
    }

    private func calendar(in zone: TimeZone?) -> Calendar {
        guard let zone else { return calendar }
        var zoned = calendar
        zoned.timeZone = zone
        return zoned
    }

    /// 换算出来的钟点当成那个时区的钟点:「明天 15:00」的「明天」按本机数,15:00 是那边的。「N 分钟后」是一瞬间,不换
    private func placed(_ date: Date, written: String, in zone: TimeZone?) -> Date {
        guard let zone, TodoDue.minutesFromNow(written.filter { !$0.isWhitespace }) == nil else { return date }
        let wall = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return self.calendar(in: zone).date(from: wall) ?? date
    }

    /// start 换算出来:哪一刻、带没带时刻
    private struct Beginning {
        let date: Date
        let hasTime: Bool
    }

    private func beginning(_ call: ToolCall, in zone: TimeZone?) throws -> Beginning {
        guard let written = text(call, "start") else { throw CalendarStoreProblem.missing("start") }
        guard let parsed = TodoDue.parse(written, now: now(), calendar: calendar) else { throw CalendarStoreProblem.unknownTime(written) }
        if zone != nil, !parsed.hasTime { throw CalendarStoreProblem.allDayTimeZone }
        return Beginning(date: placed(parsed.date, written: written, in: zone), hasTime: parsed.hasTime)
    }

    /// end:「HH:mm」算开始那一天的时刻;别的说法交给 `TodoDue`(拿开始的时刻当「现在」)。没给 nil
    private func end(_ call: ToolCall, after start: Date, in zone: TimeZone?) throws -> Date? {
        guard let written = text(call, "end") else { return nil }
        if let time = CalendarTools.clock(written) {
            guard let date = self.calendar(in: zone).date(bySettingHour: time.hour, minute: time.minute, second: 0, of: start) else {
                throw CalendarStoreProblem.unknownTime(written)
            }
            return date
        }
        guard let parsed = TodoDue.parse(written, now: start, calendar: calendar) else { throw CalendarStoreProblem.unknownTime(written) }
        return placed(parsed.date, written: written, in: zone)
    }

    /// 全天的结束归到第二天 0 点;别的原样
    private static func settled(_ draft: EventDraft, calendar: Calendar) -> EventDraft {
        var draft = draft
        if draft.allDay {
            draft.start = calendar.startOfDay(for: draft.start)
            draft.end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: draft.end.addingTimeInterval(-1))) ?? draft.end
        }
        return draft
    }

    /// 结束晚于开始、不跨天(全天的:结束是第二天 0 点,算不跨)
    private func check(_ draft: EventDraft, calendar: Calendar) throws {
        guard draft.end > draft.start else { throw CalendarStoreProblem.badRange }
        guard calendar.startOfDay(for: draft.end.addingTimeInterval(-1)) == calendar.startOfDay(for: draft.start) else { throw CalendarStoreProblem.crossDay }
    }

    /// 要改、要取消的那一条:按编号取,只认勾选了的日历里的;重复的要指明是哪一次,有参会人的不碰
    private func original(_ call: ToolCall) async throws -> CalendarEvent {
        guard let id = text(call, "id") else { throw CalendarStoreProblem.missing("id") }
        guard let event = try await store.event(id: id) else { throw CalendarStoreProblem.notFound }
        let selected = gate.state.calendarIDs
        if !selected.isEmpty, let owner = event.calendarID, !selected.contains(owner) { throw CalendarStoreProblem.notFound }
        if event.recurring, EventReference(id).occurrence == nil { throw CalendarStoreProblem.recurring }
        if event.hasAttendees { throw CalendarStoreProblem.hasAttendees }
        return event
    }

    /// 取消之后原样再加一条要给的几项
    static func again(_ event: CalendarEvent, calendar: Calendar) -> String {
        var parts = ["title「\(event.title)」", "start「\(stamp(event.start, allDay: event.allDay, calendar: calendar))」"]
        if !event.allDay { parts.append("end「\(clock(event.end, calendar: calendar))」") }
        if let location = event.location, !location.isEmpty { parts.append("location「\(location)」") }
        if let notes = event.notes, !notes.isEmpty { parts.append("notes「\(notes)」") }
        return parts.joined(separator: "、")
    }

    private static func stamp(_ date: Date, allDay: Bool, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let day = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        return allDay ? day : day + " " + clock(date, calendar: calendar)
    }

    private static func clock(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    /// 模型常给没用的可选参数填空串,当没给
    private func text(_ call: ToolCall, _ key: String) -> String? {
        guard let value = call.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    // MARK: - 工具定义(说明跟着工具走:用户可以整份换掉系统提示词,只有这些说明永远在)

    static let write: [ToolSpec] = [
        ToolSpec(name: MainAgentToolName.calendarAdd, description: """
        往系统日历建一条日程,放进设置「日程」页选的那个日历。title 是名字;start 是开始(明天 14:00、1月10日 9:30、周四、20分钟后、\
        2027-01-05 09:00;只写日子的算全天);end 是结束(HH:mm 算开始那一天;不填:有时刻的是开始后 1 小时,全天的一天)。\
        timezone 只在用户说的是别处的时间时给(IANA 名字,如 America/New_York):start、end 的钟点就按那边算,全天的不给。\
        location、notes 可选。不能跨天。要用户亲口说;写之前会弹放行卡。
        """, parameters: [
            ToolParam(type: "string", name: "title", description: "日程的名字", required: true),
            ToolParam(type: "string", name: "start", description: "开始的时刻或日子", required: true),
            ToolParam(type: "string", name: "end", description: "结束的时刻或日子,不填见说明", required: false),
            ToolParam(type: "string", name: "timezone", description: "钟点按哪个时区算,不填是本机", required: false),
            ToolParam(type: "string", name: "location", description: "地点", required: false),
            ToolParam(type: "string", name: "notes", description: "备注", required: false),
        ], needsFreshObservation: false),
        ToolSpec(name: MainAgentToolName.calendarUpdate, description: """
        改一条日程,只给要改的字段:id(calendar_events 每行末尾的编号)、title、start、end、timezone、location、notes(说法同 calendar_add)。\
        只改 start 不填 end 是挪:原来多长还多长;要改长短就给 end。重复的日程只改这一次(用 calendar_events 给的完整编号),\
        改整串请用户去日历应用。有参会人的改不了。要用户亲口说;写之前会弹放行卡。
        """, parameters: [
            ToolParam(type: "string", name: "id", description: "日程的编号", required: true),
            ToolParam(type: "string", name: "title", description: "新的名字", required: false),
            ToolParam(type: "string", name: "start", description: "新的开始", required: false),
            ToolParam(type: "string", name: "end", description: "新的结束", required: false),
            ToolParam(type: "string", name: "timezone", description: "钟点按哪个时区算;只给它就只换记着的时区,时刻不动", required: false),
            ToolParam(type: "string", name: "location", description: "新的地点", required: false),
            ToolParam(type: "string", name: "notes", description: "新的备注", required: false),
        ], needsFreshObservation: false),
        ToolSpec(name: MainAgentToolName.calendarCancel, description: """
        取消(删掉)一条日程,id 是 calendar_events 每行末尾的编号;结果里带着原文,用户要恢复就原样再建。重复的日程只取消这一次,\
        整串取消请用户去日历应用。有参会人的取消不了。要用户亲口说;每次都弹放行卡。
        """, parameters: [
            ToolParam(type: "string", name: "id", description: "日程的编号", required: true),
        ], needsFreshObservation: false),
    ]
}
