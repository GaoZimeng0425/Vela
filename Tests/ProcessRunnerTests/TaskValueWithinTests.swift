import Foundation
import Testing
import TestWaits
@testable import ProcessRunner

/// `Task.value(within:)`:等一个任务出结果,最多等到上限;到点、或等的这一方被取消,都给 nil,被等的任务照跑。
@Suite(.timeLimit(.minutes(5)))
struct TaskValueWithinTests {
    @Test("出了结果就给")
    func givesResult() async {
        let quick = Task { 42 }
        #expect(await quick.value(within: .seconds(60)) == 42)
    }

    @Test("到点还没完:给 nil,任务不被取消")
    func timeoutDoesNotCancel() async {
        let slow = Task { try? await Task.sleep(for: .seconds(3600)); return 1 }
        #expect(await slow.value(within: .milliseconds(100)) == nil)
        #expect(!slow.isCancelled)
        slow.cancel() // 收尾,不留空睡的任务
    }

    @Test("等的这一方被取消:立即给 nil,被等的照跑")
    func waiterCancelled() async {
        let never = Task { try? await Task.sleep(for: .seconds(3600)); return 1 }
        let waiter = Task { await never.value(within: .seconds(600)) }
        waiter.cancel()
        let got = await TestWaits.value(waiter) // 结果本身是 Int?,TestWaits.value 外面还包一层
        #expect(got.flatMap { $0 } == nil)
        #expect(!never.isCancelled)
        never.cancel()
    }
}
