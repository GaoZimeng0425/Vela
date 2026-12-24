import Testing
import TestWaits
@testable import Vela

/// 上屏留影平时不跑,这里只验它的截屏等待有上限;不真的截屏
@MainActor
@Suite("上屏留影的截屏上限", .timeLimit(.minutes(1)))
struct WindowSnapshotLimitTests {
    private final class Screen {
        var reply: CheckedContinuation<Void, Never>?
        var finished = false
    }

    @Test("系统一直不回话、也不认取消:到上限就报错,写明停在系统截屏;回了话的照常往下走")
    func givesUpOnSilence() async throws {
        let screen = Screen()
        let error = await #expect(throws: WindowSnapshot.CaptureStuck.self) {
            try await WindowSnapshot.withinLimit(.milliseconds(50)) { await withCheckedContinuation { screen.reply = $0 } }
        }
        #expect(error?.description.hasPrefix("停在系统截屏") == true)
        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { screen.reply != nil })
        screen.reply?.resume()

        try await WindowSnapshot.withinLimit(ChatWindowApprovalProbe.patience) { screen.finished = true }
        #expect(screen.finished)
    }
}
