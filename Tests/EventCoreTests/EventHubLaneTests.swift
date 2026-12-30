import Foundation
import Synchronization
import Testing
@testable import EventCore

/// 卡住某一条的准备,直到放行
private final class Held: Sendable {
    private let arrived = AsyncStream.makeStream(of: Void.self)
    private let released = AsyncStream.makeStream(of: Void.self)

    func pass(_ event: SourceEvent) async -> SourceEvent {
        guard event.id == "slow" else { return event }
        arrived.continuation.yield()
        for await _ in released.stream { break }
        return event
    }

    func arrival() async {
        for await _ in arrived.stream { break }
    }

    func open() {
        released.continuation.yield()
    }
}

@Suite("外来事件按来路排队", .timeLimit(.minutes(5)))
struct EventHubLaneTests {
    private static func event(_ id: String) -> SourceEvent {
        SourceEvent(id: id, type: "note.a", summary: id, body: .object([:]))
    }

    @Test("一条路上卡着:别的来路照常落库,同一条路的不越过去")
    func lanes() async throws {
        let held = Held()
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, preparing: { await held.pass($0) })
        let slow = Task { await hub.submit(Self.event("slow"), from: "plugin", lane: "a") }
        await held.arrival()
        let behind = Task { await hub.submit(Self.event("behind"), from: "plugin", lane: "a") }
        #expect(await hub.submit(Self.event("other-lane"), from: "plugin", lane: "b").recorded != nil)
        #expect(await hub.submit(Self.event("other-source"), from: "keyboard").recorded != nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try store.events(ofType: "note.a").events.map(\.id) == ["other-lane", "other-source"])
        held.open()
        _ = await (slow.value, behind.value)
        #expect(try store.events(ofType: "note.a").events.map(\.id) == ["other-lane", "other-source", "slow", "behind"])
    }

    @Test("不给 lane 的按来源分队")
    func sourceIsDefaultLane() async throws {
        let held = Held()
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, preparing: { await held.pass($0) })
        let slow = Task { await hub.submit(Self.event("slow"), from: "webhook") }
        await held.arrival()
        let behind = Task { await hub.submit(Self.event("behind"), from: "webhook") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(try store.events(ofType: "note.a").events.isEmpty)
        held.open()
        _ = await (slow.value, behind.value)
        #expect(try store.events(ofType: "note.a").events.map(\.id) == ["slow", "behind"])
    }
}
