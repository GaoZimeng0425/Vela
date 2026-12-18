import Foundation
import Testing
import UsageStats

@Suite(.timeLimit(.minutes(1))) struct UsageStatsTests {
    private func tempURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-stats-\(UUID().uuidString)", isDirectory: true)
        return dir.appendingPathComponent("stats.json")
    }

    @Test func recordAccumulatesTodayAndTotal() async {
        let store = JSONUsageStatsStore(fileURL: tempURL(), now: { Date(timeIntervalSince1970: 1_800_000_000) })
        await store.record(dictationFinal: "你好 world")
        await store.record(dictationFinal: "重构一下")
        let today = await store.today()
        let total = await store.total()
        #expect(today == DayStats(sessions: 2, characters: 12))
        #expect(total == today)
    }

    @Test func persistsAcrossInstances() async {
        let url = tempURL()
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        let a = JSONUsageStatsStore(fileURL: url, now: { fixed })
        await a.record(dictationFinal: "abc")
        let b = JSONUsageStatsStore(fileURL: url, now: { fixed })
        let total = await b.total()
        #expect(total == DayStats(sessions: 1, characters: 3))
    }

    @Test func dayRolloverSeparates() async {
        // Sendable 闭包不能捕获 var——用 Box 包一层
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var stampStorage = Date(timeIntervalSince1970: 1_800_000_000)
            var value: Date {
                get { lock.lock(); defer { lock.unlock() }; return stampStorage }
                set { lock.lock(); defer { lock.unlock() }; stampStorage = newValue }
            }
        }
        let clock = Clock()
        let store = JSONUsageStatsStore(fileURL: tempURL(), now: { clock.value })
        await store.record(dictationFinal: "aaaa")
        clock.value += 86_400  // 次日
        await store.record(dictationFinal: "bb")
        let today = await store.today()
        let total = await store.total()
        #expect(today == DayStats(sessions: 1, characters: 2))
        #expect(total == DayStats(sessions: 2, characters: 6))
    }

    @Test func estimatedMinutesReasonable() async {
        let store = JSONUsageStatsStore(fileURL: tempURL())
        // 600 字:600*(1/60-1/250) ≈ 7.6 → 8 分钟
        let mins = await store.estimatedMinutesSaved(DayStats(sessions: 5, characters: 600))
        #expect(mins >= 7 && mins <= 8)
    }
}
