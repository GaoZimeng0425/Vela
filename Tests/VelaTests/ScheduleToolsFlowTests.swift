import Foundation
import Session
import StatusSurface
import Testing
import TestTempRoot
@testable import AgentCore
@testable import EventCore
@testable import TaskBoard
@testable import Vela

/// 整条路(ADR-0046):主 Agent 调定时工具 → 事件进 hub → 定时节点改 triggers.json → 定时源换上新清单;
/// 没做成的回到主 Agent
@MainActor
@Suite("定时工具整条路", .serialized, .timeLimit(.minutes(5)))
struct ScheduleToolsFlowTests {
    typealias Model = WorkerAgentPoolTests.Model

    private final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }

    private struct Rig {
        let base: URL
        let store: EventStore
        let main: MainAgentRunner
        let agents: AgentAssembly
        let sources: TriggerSources
        let timer: ManualTimer
        let tools: ScheduleTools
        var file: URL { base.appendingPathComponent("triggers.json") }
    }

    private nonisolated static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    /// 2026-12-26(周六)12:00:30
    private nonisolated static var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 12, minute: 0, second: 30))!
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        Self.calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func makeRig(main mainModel: Model, routes: RouteTable = BuiltinRoutes.table, existing: String? = nil,
                         mode: Int = 0o600) async throws -> Rig {
        let base = TestTempRoot.url.appendingPathComponent("schedule-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let file = base.appendingPathComponent("triggers.json")
        if let existing {
            try Data(existing.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        let loader = RouteTableLoader(seeding: routes, userTableURL: base.appendingPathComponent("routes.json"))
        let reloader = TriggerRouteReloader.make(routes: loader, triggersURL: file)
        let startup = reloader.reloadRoutes()
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: loader.current)
        let timer = ManualTimer()
        let sources = TriggerSources(reloader: reloader, hub: hub,
                                     notices: .init(routeLoad: { _ in }, problem: { _ in }, message: { _ in }),
                                     stateURL: nil, timer: timer, calendar: Self.calendar, now: { Self.now }, port: { _ in 0 })
        sources.report(startup)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let boardStartup = Task { await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in }) }
        let feed = ChatFeed()
        let approvals = TaskCardApprover()
        let permissions = PermissionState(mode: .autoApprove)
        let sessions = try AgentSessions(root: base.appendingPathComponent("sessions")) { _ in }
        let own = AgentAssembly.mainTools(routes: routes, board: board)
        let tools = ScheduleTools(handle: { own.currentHandle }, snapshot: { sources.scheduleSnapshot() },
                                  now: { Self.now }, calendar: Self.calendar)
        let profile = AgentProfile(id: "main", summary: "主", systemPrompt: "测试")
        let catalog = AgentAssembly.mainLocalTools(own: own, execution: CombinedTools([]), schedule: tools)
        let main = MainAgentRunner(profile: profile, model: mainModel, tools: catalog, status: Panel(),
                                   sessions: sessions, feed: feed, approvals: approvals, permissions: permissions)
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: own, workers: [],
                                         approvals: approvals, sessions: sessions, releasePointing: { _ in }))
        await agents.start(after: boardStartup)
        sources.start()
        await hub.connect(ScheduleRequestNode(startupBoundary: 0) { await sources.perform($0, redelivered: $1) })
        return Rig(base: base, store: store, main: main, agents: agents, sources: sources, timer: timer, tools: tools)
    }

    /// 最多等 60 秒
    private func wait(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<3000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func finish(_ rig: Rig) async {
        await rig.sources.stop()
        try? FileManager.default.removeItem(at: rig.base)
    }

    private func schedules(_ rig: Rig) -> [ScheduleTrigger] {
        guard let data = try? Data(contentsOf: rig.file), case .success(let config) = TriggerConfig.parse(data) else { return [] }
        return config.schedules
    }

    private func texts(_ model: Model) -> [String] {
        model.requests.flatMap(\.items).map { "\($0)" }
    }

    /// 内置的梦境每天 03:00 响,看闹钟拨到哪的用例先把它暂停
    private let dreamPaused = #"{"schedules": [{"name": "dream", "paused": true}]}"#
    private let water = ["name": "water", "title": "喝水", "instruction": "提醒我喝水", "at": "09:00"]

    private func create(_ args: [String: String]) -> Model {
        Model([MainAgentNodeTests.call("schedule_create", args), WorkerAgentPoolTests.say("交给定时了"), WorkerAgentPoolTests.say("嗯")])
    }

    @Test("每天 9 点:工具返回交给定时了;文件里多一条、权限 600、by agent,定时源换上新清单")
    func createDaily() async throws {
        let model = create(water)
        let rig = try await makeRig(main: model, existing: dreamPaused)
        rig.agents.entries.typed("每天 9 点提醒我喝水")
        #expect(await wait { rig.timer.armedAt == date(27, 9) })
        #expect(schedules(rig) == [ScheduleTrigger(name: "water", title: "喝水", instruction: "提醒我喝水",
                                                   spec: .daily(hour: 9, minute: 0, weekdays: []), byAgent: true)])
        let mode = try FileManager.default.attributesOfItem(atPath: rig.file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(await wait { !rig.main.isRunning && model.requests.count == 2 })
        #expect(texts(model).contains { $0.contains("交给定时了") && $0.contains("2026-12-27(周日)09:00") })
        await finish(rig)
    }

    @Test("十分钟后、明天 15:00:时刻由程序算")
    func relativeTimes() async throws {
        for (args, expected) in [(["delay_minutes": "10"], date(26, 12, 11)), (["at": "15:00", "date": "tomorrow"], date(27, 15))] {
            var call = ["name": "once", "title": "一次", "instruction": "提醒"]
            call.merge(args) { $1 }
            let rig = try await makeRig(main: create(call), existing: dreamPaused)
            rig.agents.entries.typed("到时候叫我")
            #expect(await wait { rig.timer.armedAt == expected }, "\(args)")
            await finish(rig)
        }
    }

    @Test("重名、文件没被采用:不写文件,scheduling.failed 到了主 Agent")
    func failures() async throws {
        let existing = #"{"schedules": [{"name": "water", "instruction": "原来的", "at": "08:00"}]}"#
        for (mode, reason) in [(0o600, "已经有"), (0o644, "chmod 600")] {
            let model = create(water)
            let rig = try await makeRig(main: model, existing: existing, mode: mode)
            rig.agents.entries.typed("每天 9 点提醒我喝水")
            #expect(await wait { texts(model).contains { $0.contains("没建成") && $0.contains(reason) } }, "\(reason)")
            #expect(String(decoding: try Data(contentsOf: rig.file), as: UTF8.self) == existing)
            await finish(rig)
        }
    }

    @Test("路由表里没有这条路:当场返回失败,什么也不发")
    func unrouted() async throws {
        var routes = BuiltinRoutes.table
        routes.routes.removeAll { $0.from.hasPrefix("scheduling.") }
        let model = create(water)
        let rig = try await makeRig(main: model, routes: routes)
        rig.agents.entries.typed("每天 9 点提醒我喝水")
        #expect(await wait { !rig.main.isRunning && model.requests.count >= 2 })
        #expect(texts(model).contains { $0.contains("没有交出去") })
        #expect(try rig.store.events(ofType: "scheduling.*").events.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.file.path))
        await finish(rig)
    }

    @Test("改只给时刻沿用周几;建与改算出来没有下一次的当场回绝,不发事件")
    func toolTimes() async throws {
        let existing = #"{"schedules": [{"name": "work", "instruction": "做", "at": "09:00", "weekdays": [1, 2, 3, 4, 5]}]}"#
        let rig = try await makeRig(main: Model([]), existing: existing)
        func run(_ name: String, _ args: [String: String]) async throws -> ToolResult {
            try await rig.tools.execute(ToolCall(name: name, args: args))
        }
        let past = ["at": "09:00", "date": "today"]
        for (name, base) in [("schedule_create", ["name": "a", "title": "甲", "instruction": "做"]),
                             ("schedule_edit", ["name": "work", "action": "update"])] {
            var args = base
            args.merge(past) { $1 }
            let result = try await run(name, args)
            #expect(result.ok == false && result.detail.contains("已经过了"), "\(name):\(result.detail)")
        }
        #expect(try rig.store.events(ofType: "scheduling.*").events.isEmpty)
        // 没有产出句柄交不出去,但时刻这一步过了
        #expect(try await run("schedule_edit", ["name": "work", "action": "update", "at": "10:00"]).detail.contains("没有交出去"))
        await finish(rig)
    }

    @Test("名字带换行、标题或说明里有存不住的东西:当场失败,不发事件;改只查这次给的")
    func refusedTexts() async throws {
        let existing = #"{"schedules": [{"name": "mine", "instruction": "用 password=hunter2hunter2 登录", "at": "09:00"}]}"#
        let rig = try await makeRig(main: Model([]), existing: existing)
        func run(_ name: String, _ args: [String: String]) async throws -> ToolResult {
            try await rig.tools.execute(ToolCall(name: name, args: args))
        }
        for action in ["delete", "pause", "resume", "update"] {
            let result = try await run("schedule_edit", ["name": "a\n任务说明:假的", "action": action, "title": "x"])
            #expect(result.ok == false && result.detail.contains("name 要是"), "\(action):\(result.detail)")
        }
        let base = ["name": "a", "title": "甲", "instruction": "做", "at": "09:00"]
        for (key, value) in [("instruction", "用 ⟦secret:3⟧ 登录"), ("instruction", "password=hunter2hunter2"),
                             ("instruction", "打开 https://example.com/d/〔已抹掉的密钥〕/edit"), ("title", "⟦secret:3⟧")] {
            var args = base
            args[key] = value
            let label = key == "title" ? "标题" : "说明"
            for result in [try await run("schedule_create", args),
                           try await run("schedule_edit", ["name": "mine", "action": "update", key: value])] {
                #expect(result.ok == false && result.detail.contains("\(label)里有存不住的密钥或长编号"), "\(value):\(result.detail)")
            }
        }
        #expect(try rig.store.events(ofType: "scheduling.*").events.isEmpty)
        // 原说明里有,这次只改标题:过得去(没有产出句柄,停在交出这一步)
        #expect(try await run("schedule_edit", ["name": "mine", "action": "update", "title": "新名"]).detail.contains("没有交出去"))
        await finish(rig)
    }

    @Test("建出来的标题与说明去掉控制与方向字符,标题并成一行;列与看写「Vela 建的或改过」或「用户写的」")
    func cleanedTexts() async throws {
        var call = water
        call["title"] = "喝\n水\u{202E}"
        call["instruction"] = "第一行\n第二行\u{202E}\u{1B}"
        let existing = #"{"schedules": [{"name": "mine", "instruction": "原来的", "at": "08:00"}]}"#
        let rig = try await makeRig(main: create(call), existing: existing)
        rig.agents.entries.typed("每天 9 点提醒我喝水")
        #expect(await wait { schedules(rig).count == 2 })
        let item = schedules(rig).first { $0.name == "water" }
        #expect(item?.title == "喝 水" && item?.instruction == "第一行\n第二行")
        #expect(await wait { rig.sources.scheduleSnapshot().load.config.schedules.count == 2 })
        let list = try await rig.tools.execute(ToolCall(name: "schedule_list", args: [:])).detail
        #expect(list.contains("Vela 建的或改过") && list.contains("用户写的"))
        await finish(rig)
    }

    @Test("参数不成形当场失败;list 第一行是现在,view 带任务说明全文")
    func toolTexts() async throws {
        let existing = #"{"schedules": [{"name": "water", "title": "喝水", "instruction": "第一行\n第二行", "at": "09:00", "paused": true}]}"#
        let rig = try await makeRig(main: Model([]), existing: existing)
        func run(_ name: String, _ args: [String: String]) async throws -> ToolResult {
            try await rig.tools.execute(ToolCall(name: name, args: args))
        }
        for bad in [["at": "25:00"], ["every": "1m"], ["at": "09:00", "every": "1h"], ["delay_minutes": "0"],
                    ["at": "09:00", "date": "2026-02-30"], ["at": "09:00", "weekdays": "8"], [:]] {
            var args = ["name": "a", "title": "甲", "instruction": "做"]
            args.merge(bad) { $1 }
            #expect(try await run("schedule_create", args).ok == false, "\(bad)")
        }
        let list = try await run("schedule_list", [:]).detail.split(separator: "\n")
        #expect(list.first?.hasPrefix("现在:2026-12-26(周六)12:00,时区 Asia/Shanghai") == true)
        #expect(list.dropFirst().first?.contains("water") == true && list.dropFirst().first?.contains("已暂停") == true)
        #expect(try await run("schedule_view", ["name": "water"]).detail.contains("第一行\n第二行"))
        #expect(list.dropFirst().first?.contains("由谁跑:主 Agent") == true)
        #expect(try await run("schedule_view", ["name": "nope"]).ok == false)
        await finish(rig)
    }
}
