import Testing

/// 开窗口、排版、画图的测试全进程同时最多跑两条,不分是哪一套:它们都占着主线程,`.serialized` 只管一套里面逐条跑,
/// 十几套一起跑时主线程的队照样排得很长,同一个进程里别的测试排不上,它们 5 秒的等待会等满
/// (2026-12-24 合并门禁实测:这样红了二十来条与窗口无关的测试)。不占窗口的测试不用标,照常并行。
///
/// 为什么是两条(同一批 363 条实测):不限要 26 秒、会红;四条 27 秒,仍红过一条;三条 29 秒;两条 37 秒;一条 63 秒。
/// 排队的时间算在各条自己的 timeLimit 里,所以标了它的套件时限至少给 3 分钟;到点被取消的退出队伍,不占位置
struct WindowTurn: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await WindowTurnQueue.shared.enter()
        do {
            try await function()
        } catch {
            await WindowTurnQueue.shared.leave()
            throw error
        }
        await WindowTurnQueue.shared.leave()
    }
}

extension Trait where Self == WindowTurn {
    /// 占主线程的窗口测试标这个,全进程排队跑
    static var windowTurn: Self { Self() }
}

/// 要换掉「减少动态效果」那个全局开关(`ReducedMotion.isOn`)、或者量的东西随它变的套件标这个:全进程一次只跑一条,
/// 免得一套换成开着的时候,另一套正在量动画。标在 `.windowTurn` 后面(两个队伍按同一个次序排,不会互相等死)
struct MotionSwitch: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await WindowTurnQueue.motion.enter()
        do {
            try await function()
        } catch {
            await WindowTurnQueue.motion.leave()
            throw error
        }
        await WindowTurnQueue.motion.leave()
    }
}

extension Trait where Self == MotionSwitch {
    static var motionSwitch: Self { Self() }
}

/// 先来先进,同时最多放 `width` 条进去
actor WindowTurnQueue {
    private struct Waiter {
        let id: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    static let shared = WindowTurnQueue(width: 2)
    /// 见 MotionSwitch
    static let motion = WindowTurnQueue(width: 1)

    private var free: Int
    private var waiting: [Waiter] = []
    private var nextID = 0

    init(width: Int) { free = width }

    var waitingCount: Int { waiting.count }

    func enter() async throws {
        try Task.checkCancellation()
        guard free == 0 else {
            free -= 1
            return
        }
        nextID += 1
        let id = nextID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { // 取消先到:那时还不在队里,没人会来叫它
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiting.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.giveUp(id) }
        }
    }

    /// 直接交给下一位,中间不放空:放空的话新来的会插到排着的前面
    func leave() {
        guard let next = waiting.first else {
            free += 1
            return
        }
        waiting = Array(waiting.dropFirst())
        next.continuation.resume()
    }

    private func giveUp(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return } // 已经轮到了
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
