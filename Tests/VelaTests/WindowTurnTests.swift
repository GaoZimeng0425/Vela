import Synchronization
import Testing
import TestWaits

@Suite("窗口测试排队跑", .timeLimit(.minutes(5)))
struct WindowTurnTests {
    /// 等到队里排着 `count` 个
    private func waits(for count: Int, in queue: WindowTurnQueue) async {
        for _ in 0..<60_000 where await queue.waitingCount != count { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(await queue.waitingCount == count)
    }

    @Test("一次只放一条进去,先来先进")
    func oneAtATime() async throws {
        let queue = WindowTurnQueue(width: 1)
        let order = Mutex<[Int]>([])
        try await queue.enter()
        var tasks: [Task<Void, Error>] = []
        for number in 1...3 {
            let task = Task {
                try await queue.enter()
                order.withLock { $0.append(number) }
                await queue.leave()
            }
            tasks.append(task)
            await waits(for: number, in: queue)
        }
        #expect(order.withLock { $0 }.isEmpty) // 前面那条没走,谁也进不去
        await queue.leave()
        for task in tasks { _ = try await TestWaits.result(task) }
        #expect(order.withLock { $0 } == [1, 2, 3])
    }

    @Test("宽度是两条时,两条同时在里面,第三条等着")
    func widthOfTwo() async throws {
        let queue = WindowTurnQueue(width: 2)
        try await queue.enter()
        try await queue.enter()
        let third = Task { try await queue.enter() }
        await waits(for: 1, in: queue)
        await queue.leave()
        _ = try await TestWaits.result(third)
        #expect(await queue.waitingCount == 0)
    }

    @Test("排着队被取消的退出来,不占位置,后面的照样轮到")
    func cancelledLeavesTheQueue() async throws {
        let queue = WindowTurnQueue(width: 1)
        try await queue.enter()
        let quitter = Task { try await queue.enter() }
        await waits(for: 1, in: queue)
        let next = Task { try await queue.enter() }
        await waits(for: 2, in: queue)
        quitter.cancel()
        await #expect(throws: CancellationError.self) { try await TestWaits.result(quitter) }
        await queue.leave()
        _ = try await TestWaits.result(next)
        #expect(await queue.waitingCount == 0)
    }
}
