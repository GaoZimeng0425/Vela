import Foundation
import Synchronization
import Testing
import TestWaits
@testable import CommonTools

/// OwnThread:在一条自己的线程上跑一段取消不掉的同步活,带总时限,到点等的一方先走(ADR-0055 验收 5)。
/// 不排共享线程池——池被占满时照常跑,是 AttachmentInterruptTests 的 imageLoadSurvivesExhaustedGlobalPool 在验收
@Suite("OwnThread:自己的线程上跑同步活", .timeLimit(.minutes(1)))
struct OwnThreadTests {
    @Test("正常路径:拿到结果")
    func returnsValue() async throws {
        let value = try await OwnThread.run(within: .seconds(5)) { 21 * 2 }
        #expect(value == 42)
    }

    /// 慢活挡在一条自己的线程上,等的这一方照常往前走
    @Test("到点等的一方先走:抛 TimedOut,不是活本身的错")
    func waiterLeavesAtDeadline() async throws {
        await #expect(throws: OwnThread.TimedOut.self) {
            try await OwnThread.run(within: .milliseconds(100)) { Thread.sleep(forTimeInterval: 1) }
        }
    }

    /// 到点那件不拖累后面的件:帮手不留残渣,下一件照常起线程、照常拿到结果
    @Test("慢的那件不拖累后面的件")
    func slowWorkDoesNotBlockNextWork() async throws {
        await #expect(throws: OwnThread.TimedOut.self) {
            try await OwnThread.run(within: .milliseconds(100)) { Thread.sleep(forTimeInterval: 1) }
        }
        let value = try await OwnThread.run(within: .seconds(5)) { "快" }
        #expect(value == "快")
    }

    @Test("调用方被取消:立刻走,不等慢的那件")
    func cancelledCallerLeavesEarly() async throws {
        let slow = Task { try await OwnThread.run(within: .seconds(5)) { Thread.sleep(forTimeInterval: 1); return 1 } }
        try await Task.sleep(for: .milliseconds(100)) // 让它起线程、进入读
        slow.cancel()
        await #expect(throws: CancellationError.self) {
            try await TestWaits.result(slow, within: .seconds(5))
        }
    }
}
