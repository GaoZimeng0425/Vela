import Foundation
import Testing
import TestTempRoot
@testable import Memory
@testable import Vela

@Suite("梦境:并页与头一天", .timeLimit(.minutes(5)))
struct DreamMergeTests {
    private func pages(_ count: Int) -> [MemoryEntry] {
        (0..<count).map { MemoryEntry(id: "页\($0)", kind: .page, date: .distantPast, line: "一行", body: "正文") }
    }

    @Test("页不多时不认并;多了也只并已有的、今晚没在单独改的")
    @MainActor
    func mergeIsGated() {
        let topics = [DreamTopic(title: "页0", merge: ["页1", "页2", "没有的", "页0"]), DreamTopic(title: "页2")]
        #expect(Dreamer.merging(topics, existing: pages(MemoryCatalog.pageLimit)).isEmpty)
        #expect(Dreamer.merging(topics, existing: pages(MemoryCatalog.pageLimit + 1)) == ["页0": ["页1"]])
    }

    @Test("头一次打算整理的那天记下来,之后不改")
    func firstDayIsRemembered() {
        let store = MemoryStore(directory: TestTempRoot.url.appendingPathComponent("first-\(UUID().uuidString)"))
        #expect(store.firstDay() == nil)
        store.rememberFirstDay("2026-12-13")
        store.rememberFirstDay("2026-12-14")
        #expect(store.firstDay() == "2026-12-13" && store.dreamtDays().isEmpty)
    }
}
