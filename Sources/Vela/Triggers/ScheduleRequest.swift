import EventCore
import Foundation

/// 发给定时这一方的请求(ADR-0046):建 / 改 / 停 / 删,经 EventHub。
/// 类型不用 `schedule.` 前缀:那是到点事件,`schedule.*` 会路由给主 Agent。
enum ScheduleRequest: Sendable, Equatable {
    case create(ScheduleTrigger)
    /// 没给的字段不改;给了时间表就换掉,只给时刻的沿用原来的周几或日期(`ScheduleSpec.applied`)
    /// `byAgent`:agent 发的,改到了内容就给这一条记上
    case update(name: String, title: String?, instruction: String?, spec: ScheduleSpec?, byAgent: Bool = false)
    case setPaused(name: String, paused: Bool)
    case delete(name: String)

    static let createType = "scheduling.create"
    static let editType = "scheduling.edit"
    static let deleteType = "scheduling.delete"
    static let failedType = "scheduling.failed"

    var name: String {
        switch self {
        case .create(let item): item.name
        case .update(let name, _, _, _, _), .setPaused(let name, _), .delete(let name): name
        }
    }

    var eventType: String {
        switch self {
        case .create: Self.createType
        case .update, .setPaused: Self.editType
        case .delete: Self.deleteType
        }
    }

    private var action: String {
        switch self {
        case .create: "create"
        case .update: "update"
        case .setPaused(_, let paused): paused ? "pause" : "resume"
        case .delete: "delete"
        }
    }

    /// 事件正文:字段名与 triggers.json 一套
    var body: JSON {
        var fields: [String: JSON] = ["name": .string(name)]
        switch self {
        case .create(let item):
            fields.merge(ScheduleTimeFields(item.spec).json) { $1 }
            fields["title"] = item.title.map(JSON.string)
            fields["instruction"] = .string(item.instruction)
            if item.byAgent { fields["by"] = .string("agent") }
        case .update(_, let title, let instruction, let spec, let byAgent):
            if byAgent { fields["by"] = .string("agent") }
            fields["action"] = .string(action)
            if let spec { fields.merge(ScheduleTimeFields(spec).json) { $1 } }
            fields["title"] = title.map(JSON.string)
            fields["instruction"] = instruction.map(JSON.string)
        case .setPaused:
            fields["action"] = .string(action)
        case .delete:
            break
        }
        return .object(fields)
    }

    static func decode(type: String, body: JSON) -> Result<ScheduleRequest, ScheduleRefusal> {
        let malformed = Result<ScheduleRequest, ScheduleRefusal>.failure(ScheduleRefusal("请求写法不对"))
        // 名字会进「没做成」那条输入:不合格的(带换行能冒充标签行)当场不认
        guard case .object(let fields) = body, case .string(let name)? = fields["name"], TriggerConfig.isValidName(name) else {
            return malformed
        }
        let text = { (key: String) -> String? in
            if case .string(let value)? = fields[key] { value } else { nil }
        }
        switch type {
        case createType:
            // 按读配置文件的同一套查一遍:不合格的请求写进去也只会让整份文件不被采用
            let data = try? JSONEncoder().encode(JSON.object(["schedules": .array([body])]))
            switch data.map(TriggerConfig.parse) {
            case .success(let config)?:
                return config.schedules.first.map { .success(.create($0)) } ?? malformed
            case .failure(let errors)?:
                return .failure(ScheduleRefusal(errors.problems.joined(separator: ";")))
            case nil:
                return malformed
            }
        case editType:
            switch text("action") {
            case "pause": return .success(.setPaused(name: name, paused: true))
            case "resume": return .success(.setPaused(name: name, paused: false))
            case "update":
                let time = fields.filter { ["at", "weekdays", "every", "date"].contains($0.key) }
                var spec: ScheduleSpec?
                if !time.isEmpty {
                    switch ScheduleSpec.parse(time, at: "时间") {
                    case .success(let parsed): spec = parsed
                    case .failure(let errors): return .failure(ScheduleRefusal(errors.problems.joined(separator: ";")))
                    }
                }
                return .success(.update(name: name, title: text("title"), instruction: text("instruction"), spec: spec,
                                        byAgent: text("by") == "agent"))
            default:
                return malformed
            }
        case deleteType:
            return .success(.delete(name: name))
        default:
            return malformed
        }
    }

    /// 没做成:送回发起方的那一条。id 按请求事件定,重投不会再送一次
    static func failure(for event: SubscriberEvent, reason: String) -> SourceEvent {
        var action = event.type == createType ? "create" : "delete"
        if case .object(let fields) = event.body, case .string(let written)? = fields["action"] { action = written }
        let name = event.subject ?? "?"
        return SourceEvent(id: "\(failedType):\(event.id)", type: failedType, subject: name, summary: event.summary,
                           body: .object(["name": .string(name), "action": .string(action), "reason": .string(reason)]))
    }

    /// 失败事件给主 Agent 的标题与正文
    static func failureText(summary: String, body: JSON) -> (title: String, text: String) {
        var fields: [String: JSON] = [:]
        if case .object(let object) = body { fields = object }
        let text = { (key: String) -> String in
            if case .string(let value)? = fields[key] { value } else { "?" }
        }
        let verb = ["create": "没建成", "delete": "没删成", "pause": "没暂停成", "resume": "没继续成"][text("action")] ?? "没改成"
        let line = { (raw: String) in EntryEventText.oneLine(EntryEventText.sanitized(raw)) }
        return ("「\(line(summary))」\(verb)", "定时 \(line(text("name"))) 这次请求\(verb):\(line(text("reason")))")
    }
}

/// 请求没做成的原因
struct ScheduleRefusal: Error, Equatable {
    let reason: String

    init(_ reason: String) {
        self.reason = reason
    }
}

/// 改动本身:请求 + 当前配置 → 新配置或原因(纯函数)
enum ScheduleChange {
    /// 成功带 nil = 已经是请求要的样子,不用写。`redelivered`:上次进程收下、没回执就退出的那条又投了一遍,
    /// 改动可能已经写进去了,认得出是同一件就当成功
    static func apply(_ request: ScheduleRequest, to config: TriggerConfig, now: Date, calendar: Calendar,
                      redelivered: Bool, history: [String: ScheduleHistory] = [:]) -> Result<TriggerConfig?, ScheduleRefusal> {
        if request.name == ScheduleTrigger.dreamName { return applyToDream(request, config: config, redelivered: redelivered) }
        let index = config.schedules.firstIndex { $0.name == request.name }
        let over = { (spec: ScheduleSpec) in spec.nextSlot(after: now, calendar: calendar) == nil }
        let passed = "那个时刻已经过了"
        let finished = { (item: ScheduleTrigger) in
            ScheduleStatus.isFinished(item, history: history[item.name], now: now, calendar: calendar)
        }
        var updated = config
        if case .create(let item) = request {
            if let index {
                // 重投的,或同一件又交了一次:内容一模一样就当建好了
                if config.schedules[index] == item { return .success(nil) }
                // 结束了的一次性项只是还留在清单里,同名的直接顶掉它
                if !finished(config.schedules[index]) { return refuse("已经有叫「\(item.name)」的定时了") }
            }
            if over(item.spec) { return refuse(passed) }
            if let index { updated.schedules[index] = item } else { updated.schedules.append(item) }
            return .success(updated)
        }
        guard let index else {
            if case .delete = request, redelivered { return .success(nil) }
            return refuse("没有叫「\(request.name)」的定时")
        }
        let old = config.schedules[index]
        var item = old
        let unchanged: String
        switch request {
        case .create:
            return .success(nil)
        case .delete:
            updated.schedules.remove(at: index)
            return .success(updated)
        case .setPaused(_, let paused):
            item.paused = paused
            unchanged = paused ? "它已经是暂停的" : "它本来就没有暂停"
            if old.paused, !paused, finished(old) { return refuse("\(passed),继续了也不会响;要用就改时间") }
        case .update(_, let title, let instruction, let spec, let byAgent):
            item.title = title ?? item.title
            item.instruction = instruction ?? item.instruction
            item.spec = spec?.applied(over: old.spec) ?? item.spec
            unchanged = "和现在一样,没有改动"
            if item.spec != old.spec, over(item.spec) { return refuse(passed) }
            if byAgent, item != old { item.byAgent = true }
        }
        if item == old { return redelivered ? .success(nil) : refuse(unchanged) }
        updated.schedules[index] = item
        return .success(updated)
    }

    /// 内置的梦境:只能改时刻、暂停(ADR-0068 第 6 条)
    private static func applyToDream(_ request: ScheduleRequest, config: TriggerConfig, redelivered: Bool) -> Result<TriggerConfig?, ScheduleRefusal> {
        var updated = config
        switch request {
        case .create: return refuse("「dream」是内置的梦境的名字,换一个")
        case .delete: return refuse("梦境是内置的,不能删;不想要就暂停它")
        case .setPaused(_, let paused): updated.dream.paused = paused
        case .update(_, let title, let instruction, let spec, _):
            guard title == nil, instruction == nil, case .daily(_, _, let weekdays)? = spec, weekdays.isEmpty, let spec else {
                return refuse("梦境每天做一次,只能改几点做")
            }
            updated.dream.spec = spec
        }
        if updated == config { return redelivered ? .success(nil) : refuse("和现在一样,没有改动") }
        return .success(updated)
    }

    private static func refuse(_ reason: String) -> Result<TriggerConfig?, ScheduleRefusal> {
        .failure(ScheduleRefusal(reason))
    }
}
