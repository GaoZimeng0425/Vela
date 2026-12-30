import Foundation
import Synchronization
import Testing
import TestWaits
@testable import CommonTools

/// OwnThread:在一条自己的线程上跑一段取消不掉的同步活,带总时限,到点等的一方先走(ADR-0058 验收 5)。
/// 不排共享线程池——池被占满时照常跑,是 AttachmentInterruptTests 的 imageLoadSurvivesExhaustedGlobalPool 在验收
@Suite("OwnThread:自己的线程上跑同步活", .timeLimit(.minutes(5)))
struct OwnThreadTests {
    @Test("正常路径:拿到结果")
    func returnsValue() async throws {
        let value = try await OwnThread.run(within: .seconds(60)) { 21 * 2 }
        #expect(value == 42)
    }

    /// 慢活挡在一条自己的线程上,等的这一方照常往前走。
    /// 慢活停在闸门上,测完才放:到点先走不跟机器快慢赛跑(时限坏了的话,闸门两分钟后自己放开,拿到的是结果,照样红)
    @Test("到点等的一方先走:抛 TimedOut,不是活本身的错")
    func waiterLeavesAtDeadline() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        await #expect(throws: OwnThread.TimedOut.self) {
            try await OwnThread.run(within: .milliseconds(100)) { _ = gate.wait(timeout: .now() + 120) }
        }
    }

    /// 到点那件不拖累后面的件:帮手不留残渣,下一件照常起线程、照常拿到结果
    @Test("慢的那件不拖累后面的件")
    func slowWorkDoesNotBlockNextWork() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        await #expect(throws: OwnThread.TimedOut.self) {
            try await OwnThread.run(within: .milliseconds(100)) { _ = gate.wait(timeout: .now() + 120) }
        }
        let value = try await OwnThread.run(within: .seconds(60)) { "快" }
        #expect(value == "快")
    }

    @Test("调用方被取消:立刻走,不等慢的那件")
    func cancelledCallerLeavesEarly() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let slow = Task { try await OwnThread.run(within: .seconds(600)) { _ = gate.wait(timeout: .now() + 120); return 1 } }
        try await Task.sleep(for: .milliseconds(100)) // 让它起线程、进入读
        slow.cancel()
        await #expect(throws: CancellationError.self) {
            try await TestWaits.result(slow)
        }
    }
}
