import Combine
import Foundation
import Testing
import TestWaits

/// 测试里等异步结果的确定性写法:被等的东西一变就发信号,每来一次信号重查一次条件。
/// 不看墙钟,判断对错不依赖调度快慢;带上限(5 秒)——实现退化、条件一直不成立时当场报红,而不是挂死
/// (续体等待不响应取消,套件的 `.timeLimit` 收不回来,兜不住)。
/// 不漏信号:查条件与登记等待在主线程的同一段同步代码里;变化先落地、再切到主线程发信号,
/// 所以变化要么在查条件之前(查得到),要么之后(叫得醒)。信号源要在被等的变化发生之前接上。
@MainActor
final class ChangeSignal {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var subscriptions: [AnyCancellable] = []

    nonisolated init() {}

    /// 任何线程都能调:切到主线程叫醒在等的(`@Published` 在 willSet 时发,切过去时值已落地)
    nonisolated func fire() {
        Task { @MainActor in self.wake() }
    }

    /// 等到条件成立(最多 5 秒,到点报红记在调用处)
    func until(_ condition: @escaping () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.boundedOnMain(sourceLocation: sourceLocation) { await self.unboundedUntil(condition) }
    }

    private func unboundedUntil(_ condition: () -> Bool) async {
        while !condition() {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    /// 一个发布者(`@Published` 的投影、`objectWillChange`)每发一次
    func watch<P: Publisher>(_ publisher: P) where P.Failure == Never {
        subscriptions.append(publisher.sink { [weak self] _ in self?.fire() })
    }

    private func wake() {
        let ready = waiters
        waiters = []
        ready.forEach { $0.resume() }
    }
}
