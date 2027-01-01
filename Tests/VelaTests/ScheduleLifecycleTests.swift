import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import EventCore
@testable import Vela

/// 定时的一辈子(ADR-0046):暂停与继续、一次性的响一次与结束、错过、改时刻、顶掉结束的同名项、设置页的保存
@MainActor
@Suite("定时的生命周期", .timeLimit(.minutes(5)))
struct ScheduleLifecycleTests {
    typealias Rig = ScheduleSourceTests.Rig

    private nonisolated static func calendar(_ zone: String = "Asia/Shanghai") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private var calendar: Calendar { Self.calendar() }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func once(_ day: Int, _ hour: Int) -> ScheduleSpec {
        .once(ScheduleDay(year: 2026, month: 12, day: day), hour: hour, minute: 0)
    }

    private func daily(_ hour: Int, _ weekdays: Set<Int> = []) -> ScheduleSpec {
        .daily(hour: hour, minute: 0, weekdays: weekdays)
    }

    private func item(_ spec: ScheduleSpec, paused: Bool = false, title: String = "喝水") -> ScheduleTrigger {
        ScheduleTrigger(name: "water", title: title, instruction: "提醒喝水", spec: spec, paused: paused, byAgent: true)
    }

    private func run(_ rig: Rig, _ items: [ScheduleTrigger], at time: Date) async {
        rig.now = time
        _ = await TestWaits.finished(rig.source.update(items))
    }

    private func status(_ rig: Rig, _ item: ScheduleTrigger) -> [String] {
        ScheduleStatus.parts(item, history: rig.source.history[item.name], now: rig.now, calendar: calendar)
    }

    private func apply(_ request: ScheduleRequest, _ items: [ScheduleTrigger], history: [String: ScheduleHistory] = [:])
        -> Result<TriggerConfig?, ScheduleRefusal> {
        ScheduleChange.apply(request, to: TriggerConfig(schedules: items), now: date(26, 12), calendar: calendar,
                             redelivered: false, history: history)
    }

    @Test("暂停的不响;继续后不补暂停期间的点")
    func paused() async {
        let rig = Rig(now: date(26, 8), calendar: calendar)
        await run(rig, [item(daily(9))], at: date(26, 8))
        await run(rig, [item(daily(9), paused: true)], at: date(26, 8, 30))
        #expect(rig.timer.armedAt == nil)
        await run(rig, [item(daily(9), paused: true)], at: date(26, 9, 30))
        await run(rig, [item(daily(9))], at: date(26, 10))
        #expect(rig.delivered.isEmpty && rig.missed.isEmpty)
        #expect(rig.timer.armedAt == date(27, 9))
    }

    @Test("一次性的只响一次,状态「已结束」带上次;换到时间靠后的时区也不再响,暂停再继续也不响")
    func onceRingsOnce() async {
        let state = ScheduleState(url: nil)
        let rig = Rig(now: date(26, 8), calendar: calendar, state: state)
        let water = item(once(26, 9))
        await run(rig, [water], at: date(26, 8))
        await run(rig, [water], at: date(26, 9))
        await run(rig, [water], at: date(26, 9, 30))
        #expect(rig.delivered.count == 1 && rig.timer.armedAt == nil)
        #expect(status(rig, water) == ["已结束", "上次 2026-12-26(周六)09:00"])
        // 卡拉奇的 09:00 是上海的 12:00
        let west = Rig(now: date(26, 12, 30), calendar: Self.calendar("Asia/Karachi"), state: state)
        await run(west, [item(once(26, 9), paused: true)], at: date(26, 12, 30))
        await run(west, [water], at: date(26, 12, 30))
        #expect(west.delivered.isEmpty && west.timer.armedAt == nil)
        #expect(ScheduleStatus.parts(water, history: west.source.history["water"], now: date(26, 10),
                                     calendar: Self.calendar("Asia/Karachi")).first == "已结束")
    }

    @Test("对话窗口的定时单子:先响的在前、暂停的在最后,一次性的响过就不列")
    func capsuleFollows() async {
        let rig = Rig(now: date(26, 8), calendar: calendar)
        func named(_ name: String, _ spec: ScheduleSpec, paused: Bool = false) -> ScheduleTrigger {
            ScheduleTrigger(name: name, title: nil, instruction: "做事", spec: spec, paused: paused)
        }
        let items = [named("paused", daily(7), paused: true), named("daily", daily(10)), named("once", once(26, 9))]
        let load = TriggerConfigLoad(config: TriggerConfig(schedules: items), origin: .file, problems: [])
        let offer = ScheduleCapsuleOffer(snapshot: { ScheduleSnapshot(load: load, history: rig.source.history) })
        rig.source.onEvaluated = { offer.refresh(now: rig.now, calendar: calendar) }
        await run(rig, items, at: date(26, 8))
        #expect(offer.entries.map(\.id) == ["once", "daily", "dream", "paused"])
        await run(rig, items, at: date(26, 9))
        #expect(offer.entries.map(\.id) == ["daily", "dream", "paused"])
    }

    @Test("错过超过 6 小时的一次性项:不补,记着没响过,状态与响过的分得开")
    func missed() async {
        let rig = Rig(now: date(26, 8), calendar: calendar)
        let water = item(once(26, 9))
        await run(rig, [water], at: date(26, 8))
        await run(rig, [water], at: date(26, 16))
        #expect(rig.delivered.isEmpty && rig.missed.count == 1)
        #expect(rig.source.history["water"] == ScheduleHistory(lastFired: date(26, 9), lastRang: nil))
        #expect(status(rig, water) == ["已结束(错过了,没响)"])
    }

    @Test("lastRang:发出的记上,之后作罢的不改它")
    func lastRang() {
        let state = ScheduleState(url: nil)
        state.sync([item(daily(9))], now: date(26, 8))
        state.markHandled("water", slot: date(26, 9))
        state.markHandled("water", slot: date(27, 9), rang: false)
        #expect(state.history["water"] == ScheduleHistory(lastFired: date(27, 9), lastRang: date(26, 9)))
    }

    @Test("改只给时刻:沿用原来的周几或那一天;原来是每隔的成每天;给了周几或日期照给的换")
    func updateClockOnly() throws {
        func updated(_ old: ScheduleSpec, _ new: ScheduleSpec) throws -> ScheduleSpec? {
            try apply(.update(name: "water", title: nil, instruction: nil, spec: new), [item(old)]).get()?.schedules.first?.spec
        }
        #expect(try updated(daily(9, [1, 2, 3, 4, 5]), daily(10)) == daily(10, [1, 2, 3, 4, 5]))
        #expect(try updated(once(27, 15), daily(16)) == once(27, 16))
        #expect(try updated(.every(minutes: 30), daily(10)) == daily(10))
        #expect(try updated(once(27, 15), daily(16, [6])) == daily(16, [6]))
        #expect(try updated(daily(9, [1]), once(28, 9)) == once(28, 9))
    }

    @Test("建:结束了的同名一次性项直接顶掉;没结束的照旧报重名")
    func createOverFinished() throws {
        let fresh = item(once(28, 9), title: "新的")
        #expect(try apply(.create(fresh), [item(once(26, 9))]).get()?.schedules == [fresh])
        // 时刻按现在的时区还没到,但响过了
        let fired = ["water": ScheduleHistory(lastFired: date(26, 9), lastRang: date(26, 9))]
        #expect(try apply(.create(fresh), [item(once(27, 9))], history: fired).get()?.schedules == [fresh])
        for old in [item(once(27, 9)), item(daily(9)), item(once(27, 9), paused: true)] {
            if case .success = apply(.create(fresh), [old]) { Issue.record("应报重名:\(old.spec.summary)") }
        }
        // 响过的一次性项也继续不了
        if case .success = apply(.setPaused(name: "water", paused: false), [item(once(27, 9), paused: true)], history: fired) {
            Issue.record("响过的不能继续")
        }
    }

    @Test("节点按启动界线认重投:界线之内的是,之后的不是")
    func redelivery() async throws {
        let hub = EventHub(store: .inMemory(), routes: BuiltinRoutes.table)
        let seen = Seen()
        await hub.connect(ScheduleRequestNode(startupBoundary: 1) { request, redelivered in
            await seen.add(request.name, redelivered)
            return nil
        })
        for name in ["a", "b"] {
            let request = ScheduleRequest.delete(name: name)
            _ = await hub.receive(SourceEvent(id: name, type: request.eventType, subject: name, summary: name, body: request.body),
                                  from: "main")
        }
        for _ in 0..<3000 where await seen.items.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await seen.items.sorted() == ["a true", "b false"])
    }

    private actor Seen {
        private(set) var items: [String] = []
        func add(_ name: String, _ redelivered: Bool) { items.append("\(name) \(redelivered)") }
    }

    // MARK: - 设置页

    @Test("表单:一次性的默认取将来的时刻;改出过去的时刻不能存,只改标题的已结束项能存")
    func draftTime() {
        let now = date(26, 12)
        var draft = ScheduleDraft(now: now, calendar: calendar)
        draft.kind = .once
        #expect(draft.spec == once(27, 9) && draft.timeProblems(now: now, calendar: calendar).isEmpty)
        #expect(ScheduleDraft(now: date(26, 8), calendar: calendar).day == ScheduleDay(year: 2026, month: 12, day: 26))
        draft.day = ScheduleDay(year: 2026, month: 12, day: 26)
        #expect(!draft.timeProblems(now: now, calendar: calendar).isEmpty)

        var ended = ScheduleDraft(existing: item(once(26, 9)), now: now, calendar: calendar)
        ended.title = "改个名"
        #expect(ended.timeProblems(now: now, calendar: calendar).isEmpty)
        ended.hour = 10
        #expect(!ended.timeProblems(now: now, calendar: calendar).isEmpty)
    }

    @Test("表单存回去:暂停与谁建的照文件里此刻的")
    func draftKeepsFields() {
        var draft = ScheduleDraft(existing: item(daily(9)), now: date(26, 12), calendar: calendar)
        draft.hour = 10
        let saved = draft.applying(to: TriggerConfig(schedules: [item(daily(9), paused: true)])).schedules
        #expect(saved == [item(daily(10), paused: true)])
    }

    private func model(_ existing: TriggerConfig) throws -> (dir: URL, sources: TriggerSources, model: TriggerSettingsModel) {
        let dir = TestTempRoot.url.appendingPathComponent("vela-schedule-life-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("triggers.json")
        try RegularFile.write(try TriggerConfig.fileData(existing), to: file)
        let routes = RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.taskRules.all)
        let reloader = TriggerRouteReloader.make(routes: routes, triggersURL: file)
        let startup = reloader.reloadRoutes()
        let now = date(26, 12)
        let sources = TriggerSources(reloader: reloader, hub: EventHub(store: .inMemory(), routes: routes.current),
                                     notices: .init(routeLoad: { _ in }, problem: { _ in }, message: { _ in }),
                                     stateURL: nil, timer: ManualTimer(), calendar: calendar, now: { now }, port: { _ in 0 })
        sources.report(startup)
        let model = TriggerSettingsModel(triggers: sources)
        model.refresh()
        return (dir, sources, model)
    }

    @Test("设置页开着时 agent 建了一条:页面上保存自己那条,不盖掉它")
    func saveKeepsAgentItem() async throws {
        let rig = try model(.empty)
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        var draft = ScheduleDraft(now: date(26, 12), calendar: calendar)
        (draft.name, draft.instruction) = ("mine", "页面上填的")
        #expect(await rig.sources.perform(.create(item(daily(9))), redelivered: false) == nil)
        let filled = draft
        let saved = try await rig.model.save({ filled.applying(to: $0) }).get()
        #expect(saved.config.schedules.map(\.name) == ["water", "mine"])
    }

    @Test("一键暂停与删除落到文件:暂停别的字段不动,删掉的不在了;梦境能暂停、删不掉")
    func inPlaceActions() async throws {
        let rig = try model(TriggerConfig(schedules: [item(daily(9)), ScheduleTrigger(name: "keep", title: nil, instruction: "留着", spec: daily(8))]))
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        func wait(_ done: () -> Bool) async throws {
            for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        }
        rig.model.togglePause("water")
        try await wait { rig.model.config.schedules.first?.paused == true }
        #expect(rig.sources.latestLoad()?.config.schedules.first == item(daily(9), paused: true))
        rig.model.togglePause(ScheduleTrigger.dreamName)
        try await wait { rig.model.config.dream.paused }
        rig.model.removeSchedule("water")
        try await wait { rig.model.config.schedules.count == 1 }
        #expect(rig.sources.latestLoad()?.config.schedules.map(\.name) == ["keep"])
        #expect(rig.sources.latestLoad()?.config.dream.paused == true)
    }

    @Test("triggers.json 没被采用时页面不给暂停 / 继续")
    func noToggleWhenRejected() async throws {
        let rig = try model(TriggerConfig(schedules: [item(daily(9))]))
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        #expect(rig.model.canEditInPlace)
        try RegularFile.write(Data("{坏了".utf8), to: rig.dir.appendingPathComponent("triggers.json"))
        #expect(await rig.sources.perform(.delete(name: "water"), redelivered: false) != nil)
        rig.model.refresh()
        #expect(!rig.model.canEditInPlace && !rig.model.problems.isEmpty)
    }

    @Test("写出来超过读的上限就不写,回原因,文件不动")
    func tooLarge() async throws {
        let rig = try model(TriggerConfig(schedules: [item(daily(9))]))
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        let file = rig.dir.appendingPathComponent("triggers.json")
        let before = try Data(contentsOf: file)
        let huge = ScheduleTrigger(name: "huge", title: nil, instruction: String(repeating: "长", count: 100_000), spec: daily(9))
        let reason = await rig.sources.perform(.create(huge), redelivered: false)
        #expect(reason?.contains("256 KiB") == true)
        #expect(try Data(contentsOf: file) == before)
    }
}
