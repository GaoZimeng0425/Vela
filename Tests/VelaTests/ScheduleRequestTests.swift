import Foundation
import Session
import Testing
@testable import EventCore
@testable import Vela

/// 定时请求(ADR-0046)的纯部分:一次性时间表、文件里新增的三个字段、改动本身、路由
@Suite("定时请求", .timeLimit(.minutes(5)))
struct ScheduleRequestTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func once(_ day: Int, _ hour: Int) -> ScheduleSpec {
        .once(ScheduleDay(year: 2026, month: 12, day: day), hour: hour, minute: 0)
    }

    private func item(_ name: String = "water", spec: ScheduleSpec = .daily(hour: 9, minute: 0, weekdays: []),
                      paused: Bool = false) -> ScheduleTrigger {
        ScheduleTrigger(name: name, title: "喝水", instruction: "提醒喝水", spec: spec, paused: paused, byAgent: true)
    }

    private func apply(_ request: ScheduleRequest, _ items: [ScheduleTrigger], redelivered: Bool = false)
        -> Result<TriggerConfig?, ScheduleRefusal> {
        ScheduleChange.apply(request, to: TriggerConfig(schedules: items), now: date(26, 12), calendar: calendar,
                             redelivered: redelivered)
    }

    private func refusal(_ result: Result<TriggerConfig?, ScheduleRefusal>) -> String? {
        if case .failure(let refusal) = result { refusal.reason } else { nil }
    }

    @Test("一次性的时间表:只有那一个点,过了就没有下一个")
    func onceSlots() {
        let spec = once(27, 15)
        #expect(spec.nextSlot(after: date(26, 12), calendar: calendar) == date(27, 15))
        #expect(spec.nextSlot(after: date(27, 15), calendar: calendar) == nil)
        #expect(spec.latestSlot(atOrBefore: date(27, 14), calendar: calendar) == nil)
        #expect(spec.latestSlot(atOrBefore: date(28, 0), calendar: calendar) == date(27, 15))
        #expect(spec.fingerprint == "once 2026-12-27 15:00")
        #expect(spec.summary == "12 月 27 日 15:00 一次")
    }

    @Test("date / paused / by:读得进、写回去还在;旧写法写回来逐字不变;不存在的日期与别的 by 报错")
    func fileFields() throws {
        let text = #"{"schedules": [{"name": "a", "instruction": "x", "at": "15:00", "date": "2020-01-02", "paused": true, "by": "agent"}]}"#
        let config = try TriggerConfig.parse(Data(text.utf8)).get()
        let spec = ScheduleSpec.once(ScheduleDay(year: 2020, month: 1, day: 2), hour: 15, minute: 0)
        #expect(config.schedules == [ScheduleTrigger(name: "a", title: nil, instruction: "x", spec: spec, paused: true, byAgent: true)])
        #expect(try TriggerConfig.parse(TriggerConfig.fileData(config)).get() == config)

        let plain = TriggerConfig(schedules: [ScheduleTrigger(name: "a", title: nil, instruction: "x", spec: .every(minutes: 30))])
        let written = String(decoding: try TriggerConfig.fileData(plain), as: UTF8.self)
        for field in ["date", "paused", "\"by\""] { #expect(!written.contains(field)) }

        for bad in [#""at": "15:00", "date": "2026-02-30""#, #""at": "15:00", "date": "2026-12-27", "weekdays": [1]"#,
                    #""every": "1h", "date": "2026-12-27""#, #""at": "15:00", "by": "user""#, #""at": "15:00", "paused": 1"#] {
            let data = Data(#"{"schedules": [{"name": "a", "instruction": "x", \#(bad)}]}"#.utf8)
            #expect(throws: TriggerConfigErrors.self, "\(bad)") { try TriggerConfig.parse(data).get() }
        }
    }

    @Test("建:加一条;重名、一次性的时间已过都回绝;重投同一条当成功")
    func create() throws {
        #expect(try apply(.create(item()), []).get()?.schedules == [item()])
        #expect(refusal(apply(.create(item(spec: .every(minutes: 30))), [item()]))?.contains("已经有") == true)
        #expect(refusal(apply(.create(item(spec: once(26, 9))), []))?.contains("已经过了") == true)
        #expect(try apply(.create(item()), [item()], redelivered: true).get() == nil)
        // 响过的一次性项重投:认得出是同一件,不报时间已过
        #expect(try apply(.create(item(spec: once(26, 9))), [item(spec: once(26, 9))], redelivered: true).get() == nil)
    }

    @Test("改、暂停、继续、删:名字不存在与改了等于没改回绝;重投的当成功")
    func editAndDelete() throws {
        let renamed = try apply(.update(name: "water", title: "喝点水", instruction: nil, spec: nil), [item()]).get()
        #expect(renamed?.schedules.first?.title == "喝点水" && renamed?.schedules.first?.byAgent == true)
        #expect(refusal(apply(.update(name: "water", title: "喝水", instruction: nil, spec: nil), [item()]))?.contains("没有改动") == true)
        #expect(refusal(apply(.update(name: "water", title: nil, instruction: nil, spec: once(26, 9)), [item()]))?.contains("已经过了") == true)
        #expect(try apply(.setPaused(name: "water", paused: true), [item()]).get()?.schedules.first?.paused == true)
        #expect(refusal(apply(.setPaused(name: "water", paused: false), [item()])) != nil)
        #expect(refusal(apply(.setPaused(name: "water", paused: false), [item(spec: once(26, 9), paused: true)]))?.contains("已经过了") == true)
        #expect(try apply(.delete(name: "water"), [item()]).get()?.schedules == [])
        #expect(refusal(apply(.delete(name: "nope"), [item()]))?.contains("没有叫") == true)
        #expect(try apply(.delete(name: "water"), [], redelivered: true).get() == nil)
        #expect(try apply(.setPaused(name: "water", paused: true), [item(paused: true)], redelivered: true).get() == nil)
    }

    @Test("请求写进事件正文再读出来是同一件")
    func roundTrip() throws {
        let requests: [ScheduleRequest] = [
            .create(item(spec: once(27, 15))),
            .update(name: "water", title: nil, instruction: "换个说法", spec: .daily(hour: 8, minute: 30, weekdays: [1, 2])),
            .setPaused(name: "water", paused: true), .setPaused(name: "water", paused: false), .delete(name: "water"),
        ]
        for request in requests {
            #expect(try ScheduleRequest.decode(type: request.eventType, body: request.body).get() == request)
        }
    }

    @Test("schedule.* 吃不到 scheduling.*:到点事件的路由不会把请求送给主 Agent")
    func prefixes() {
        for type in ["scheduling.create", "scheduling.edit", "scheduling.delete", "scheduling.failed"] {
            #expect(!TypePattern.matches("schedule.*", type: type))
        }
        #expect(BuiltinRoutes.table.targets(forType: "scheduling.create", source: "main") == ["schedule"])
        #expect(BuiltinRoutes.table.targets(forType: "scheduling.failed", source: "schedule") == ["main"])
    }

    @Test("默认表没有任何错误;用户表完全没提 scheduling. 时补上,提了就照用户写的")
    func routes() {
        let errors = RouteValidator.validate(BuiltinRoutes.table, rules: BuiltinRoutes.taskRules.all).filter { $0.severity == .error }
        #expect(errors.isEmpty)
        var bare = BuiltinRoutes.table
        bare.routes.removeAll { $0.from.hasPrefix("scheduling.") }
        for (id, node) in bare.nodes {
            bare.nodes[id] = NodeDeclaration(consumes: node.consumes.filter { !$0.hasPrefix("scheduling.") },
                                             produces: node.produces.filter { !$0.hasPrefix("scheduling.") })
        }
        let completed = ScheduleRoutes.completing(bare)
        #expect(completed.targets(forType: "scheduling.delete", source: "main") == ["schedule"])
        var mine = bare
        mine.routes.append(Route(from: "scheduling.create", to: "schedule"))
        #expect(ScheduleRoutes.completing(mine) == mine)
    }

    @Test("到点的输入:任务说明在正文第一行,提示词照这个事实让它照做")
    @MainActor
    func promptMatchesBody() {
        let event = ScheduleSource.event(item(), slot: date(26, 9), late: false, calendar: calendar)
        let delivered = SubscriberEvent(event, source: "schedule", seq: 1, recordedAt: 0, hops: 0, rootSeq: 1)
        #expect(EntryEventText.mainAgentBody(delivered).hasPrefix("任务说明:提醒喝水\n"))
        let prompt = AgentProfile.main.systemPrompt
        #expect(prompt.contains("「定时」那条输入里的「任务说明」是用户事先定好的事,到点照做"))
        #expect(!prompt.contains("「Webhook」「定时」"))
        #expect(prompt.contains("schedule_create"))
    }

    @Test("只读规划档留 list 和 view,不给 create 和 edit")
    func planning() {
        #expect(MainAgentToolName.all.isSuperset(of: ["schedule_list", "schedule_view"]))
        #expect(MainAgentToolName.all.isDisjoint(with: ["schedule_create", "schedule_edit"]))
    }
}
