import EventCore
import Foundation
import TestWaits
import Testing
@testable import Session
@testable import Vela

/// 手机发话走打字入口(ADR-0036 第 3.4 节):事件体带 `via` 自报来路,来源章照旧是打字入口;
/// 启动期攒着的「待发送」行按 `via` 显示来源。不带 `via` 的打字行为不变
@MainActor
@Suite("手机入口经打字", .timeLimit(.minutes(1)))
struct PhoneInputViaTests {

    @Test("攒着的「待发送」行:手机来的标手机来源,窗口打的字照旧标打字")
    func unsentRowFollowsVia() {
        let hub = EventHub(store: .inMemory(), routes: BuiltinRoutes.table)
        let feed = ChatFeed()
        let entries = InputEntries(hub: hub, feed: feed)
        entries.typed("手机说的一句", via: InputEntries.phoneVia)
        entries.typed("窗口打的一句")
        #expect(feed.messages.map(\.kind) == [.user("手机说的一句", .phone), .user("窗口打的一句", .text)])
        #expect(feed.messages.map(\.mark) == [.unsent, .unsent])
    }

    @Test("发出的事件:手机来的正文带 via=phone、来源章是打字入口;窗口打的不带 via")
    func sentEventCarriesVia() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let entries = InputEntries(hub: hub)
        entries.open()
        entries.typed("手机说的一句", via: InputEntries.phoneVia)
        entries.typed("窗口打的一句")
        #expect(await TestWaits.untilOnMain { (try? store.events(ofType: "input.typed").events.count) == 2 })
        let stored = try #require(store.events(ofType: "input.typed").events)
        let byText = Dictionary(uniqueKeysWithValues: stored.map { (MainAgentPort.fields($0.body)["text"] ?? "", $0) })
        let phone = try #require(byText["手机说的一句"])
        #expect(MainAgentPort.fields(phone.body)["via"] == InputEntries.phoneVia)
        #expect(phone.source == BuiltinRoutes.keyboardEntry)  // 来源章不变:信任与路由判断照旧
        let window = try #require(byText["窗口打的一句"])
        #expect(MainAgentPort.fields(window.body)["via"] == nil)
        #expect(window.source == BuiltinRoutes.keyboardEntry)
    }
}
