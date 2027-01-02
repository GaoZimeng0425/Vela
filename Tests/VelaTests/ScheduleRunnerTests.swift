import Foundation
import Testing
import TestTempRoot
@testable import EventCore
@testable import Session
@testable import Vela

/// 定时的事由谁跑(ADR-0064 决定 12):就是 routes.json 里的一条精确路由
@MainActor
@Suite("定时由谁跑", .timeLimit(.minutes(5)))
struct ScheduleRunnerTests {
    private struct Rig {
        let dir: URL
        let sources: TriggerSources
        let loader: RouteTableLoader

        /// 这条定时到点时投给谁
        func targets(_ name: String) -> [String] {
            loader.current.targets(forType: "schedule.\(name)", source: TriggerConfig.scheduleEntry)
        }

        /// routes.json 里写着的这条定时的精确路由
        func written(_ name: String) throws -> [String] {
            let data = try Data(contentsOf: dir.appendingPathComponent("routes.json"))
            return try JSONDecoder().decode(RouteTable.self, from: data).routes
                .filter { $0.from == "schedule.\(name)" }.map(\.to)
        }
    }

    private let water = ScheduleTrigger(name: "water", title: nil, instruction: "提醒喝水", spec: .every(minutes: 30))

    private func named(_ name: String) -> ScheduleTrigger {
        ScheduleTrigger(name: name, title: nil, instruction: "提醒喝水", spec: .every(minutes: 30))
    }

    private func rig(_ existing: [ScheduleTrigger]) throws -> Rig {
        let dir = TestTempRoot.url.appendingPathComponent("vela-schedule-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("triggers.json")
        try RegularFile.write(try TriggerConfig.fileData(TriggerConfig(schedules: existing)), to: file)
        let workers = BuiltinRoutes.workerKinds
        let loader = RouteTableLoader(seeding: BuiltinRoutes.defaultTable(workers: workers),
                                      userTableURL: dir.appendingPathComponent("routes.json"),
                                      rules: BuiltinRoutes.routeRules(for: .empty, workers: workers).all)
        let reloader = TriggerRouteReloader.make(routes: loader, triggersURL: file, workerKinds: workers)
        let startup = reloader.reloadRoutes()
        let sources = TriggerSources(reloader: reloader, hub: EventHub(store: .inMemory(), routes: loader.current),
                                     notices: .init(routeLoad: { _ in }, problem: { _ in }, message: { _ in }),
                                     stateURL: nil, timer: ManualTimer(), port: { _ in 0 })
        sources.report(startup)
        return Rig(dir: dir, sources: sources, loader: loader)
    }

    @Test("选了别的 agent:到点直接给它;之后不动这一项地保存,路由还在;换回主 Agent 就摘掉")
    func assignKeepAndReset() async throws {
        let rig = try rig([water])
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        _ = try await rig.sources.save(assigning: ScheduleAssignment(name: "water", runner: "desktop")) { $0 }.get()
        #expect(rig.targets("water") == ["desktop"])
        // 直通过去的活做完,结果照旧回主 Agent
        #expect(rig.loader.current.targets(forType: "task.completed", source: "desktop").contains(AgentProfile.mainID))
        _ = try await rig.sources.save { config in
            var config = config
            config.schedules[0].instruction = "改过"
            return config
        }.get()
        #expect(rig.targets("water") == ["desktop"])
        #expect(await rig.sources.scheduleRunners().current == ["water": "desktop"])
        // 主 Agent 的定时工具照这一份说由谁跑
        #expect(await rig.sources.scheduleSnapshot().runner(of: "water") == "由谁跑:desktop")
        _ = try await rig.sources.save(assigning: ScheduleAssignment(name: "water", runner: AgentProfile.mainID)) { $0 }.get()
        #expect(rig.targets("water") == ["main"])
        #expect(try rig.written("water") == [])
    }

    @Test("页面删、agent 删、改名,原来那条精确路由一并清掉")
    func cleanup() async throws {
        let rig = try rig([water, named("tea"), named("walk")])
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        for name in ["water", "tea", "walk"] {
            _ = try await rig.sources.save(assigning: ScheduleAssignment(name: name, runner: "desktop")) { $0 }.get()
            #expect(try rig.written(name) == ["desktop"])
        }
        _ = try await rig.sources.save { config in
            var config = config
            config.schedules.removeAll { $0.name == "water" }
            return config
        }.get()
        #expect(await rig.sources.perform(.delete(name: "tea"), redelivered: false) == nil)
        _ = try await rig.sources.save { config in
            var config = config
            config.schedules[0] = ScheduleTrigger(name: "stroll", title: nil, instruction: "走走", spec: .every(minutes: 30))
            return config
        }.get()
        for name in ["water", "tea", "walk", "stroll"] {
            #expect(try rig.written(name) == [])
            #expect(rig.targets(name) == ["main"])
        }
    }

    @Test("手改文件删掉的定时留下的路由,同名新建时不沿用")
    func staleRouteNotInherited() async throws {
        let rig = try rig([water])
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        _ = try await rig.sources.save(assigning: ScheduleAssignment(name: "water", runner: "desktop")) { $0 }.get()
        try RegularFile.write(try TriggerConfig.fileData(TriggerConfig()), to: rig.dir.appendingPathComponent("triggers.json"))
        #expect(await rig.sources.perform(.create(water), redelivered: false) == nil)
        #expect(try rig.written("water") == [])
        #expect(rig.targets("water") == ["main"])
    }

    @Test("手写了几条同名的精确路由:几个都写出来,不只第一个")
    func severalRunners() {
        let routes = ["desktop", "main", "desktop"].map { Route(from: "schedule.water", to: $0) }
        #expect(RouteEdits.scheduleRunners(in: RouteTable(nodes: [:], routes: routes)) == ["water": "desktop、main"])
        #expect(RouteEdits.scheduleRunners(in: RouteTable(nodes: [:], routes: [routes[1]])) == [:])
    }

    @Test("下拉里没有外部 agent;指给接不了的就整次不存")
    func choicesAndRefusal() async throws {
        let rig = try rig([water])
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        #expect(await rig.sources.scheduleRunners().choices == ["desktop"])
        let file = rig.dir.appendingPathComponent("triggers.json")
        let before = try Data(contentsOf: file)
        let result = await rig.sources.save(assigning: ScheduleAssignment(name: "water", runner: "nobody")) { config in
            var config = config
            config.schedules[0].instruction = "改过"
            return config
        }
        #expect(throws: TriggerConfigSaveError.self) { try result.get() }
        #expect(try Data(contentsOf: file) == before)
        #expect(try rig.written("water") == [])
    }
}
