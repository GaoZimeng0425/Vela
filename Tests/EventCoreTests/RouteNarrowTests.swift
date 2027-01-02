import Testing
@testable import EventCore

/// ADR-0064 决定 6:精确路由把一件事交给别的身份时,交给主 Agent 的那条通配路由对它不再生效
@Suite("RouteTable:精确路由盖过主 Agent 的通配")
struct RouteNarrowTests {
    private let table = RouteTable(nodes: [:], routes: [
        Route(from: "webhook.*", to: "main"),
        Route(from: "task.*", to: "board"),
        Route(from: "webhook.ci", to: "desktop"),
        Route(from: "task.desktop", to: "desktop"),
        Route(from: "webhook.log", to: "main"),
        Route(from: "webhook.log", to: "desktop", source: "elsewhere"),
    ])

    @Test("直接交给别的身份的那一件,主 Agent 不再被叫醒;别的事照旧;看板不受影响")
    func narrow() {
        #expect(table.targets(forType: "webhook.ci", source: "webhook") == ["desktop"])
        #expect(table.targets(forType: "webhook.other", source: "webhook") == ["main"])
        #expect(table.targets(forType: "task.desktop", source: "main") == ["board", "desktop"])
    }

    @Test("精确路由自己写着主 Agent,或因来源对不上没命中:不收窄")
    func keeps() {
        #expect(table.targets(forType: "webhook.log", source: "webhook") == ["main"])
        #expect(table.targets(forType: "webhook.log", source: "elsewhere") == ["main", "desktop"])
    }
}
