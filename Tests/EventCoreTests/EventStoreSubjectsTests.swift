import Testing
@testable import EventCore

@Suite("只取编号")
struct EventStoreSubjectsTests {
    @Test("按类型取 subject:通配与精确都认,没有 subject 的不算")
    func subjects() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store)
        for (id, type, subject) in [("1", "outcome.failed.a", "k1"), ("2", "outcome.answered.a", "k2"), ("3", "outcome", "k3"),
                                    ("4", "action.a", "k4"), ("5", "outcome.failed.a", nil)] {
            _ = await hub.submit(SourceEvent(id: id, type: type, subject: subject, summary: "", body: .object([:])), from: "x")
        }
        #expect(try store.subjects(ofType: "outcome.*") == ["k1", "k2"])
        #expect(try store.subjects(ofType: "action.a") == ["k4"])
    }
}
