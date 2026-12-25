import AgentCore
import Foundation
import Testing
import TestWaits
@testable import Session

/// 别处的同类卡(ADR-0025 第 9 节):这张卡上各类都在别处同意了才收,交回去重新裁决
@MainActor
@Suite("别处同意后收卡", .timeLimit(.minutes(1)))
struct ApprovalCoverTests {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var on: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private func ask(_ center: TaskCardApprover, _ taskID: String, _ flag: Flag) -> Task<Approval, Never> {
        Task { await center.approver(for: taskID).approve(ApprovalRequest(reason: taskID, covered: { flag.on })) }
    }

    @Test("判完到挂卡之间别处已经同意:不挂,直接交回去重新裁决")
    func coveredBeforeShown() async {
        let center = TaskCardApprover()
        let flag = Flag()
        flag.on = true
        #expect(await TestWaits.value(ask(center, "a", flag)) == .recheck)
        #expect(center.pending.isEmpty)
    }

    @Test("挂着的与排着的:同意齐了的收成重新裁决,没齐的不动")
    func coveredCardsSettle() async {
        let center = TaskCardApprover()
        let agreed = Flag(), half = Flag()
        let shown = ask(center, "a", agreed)
        #expect(await TestWaits.untilOnMain { center.pending.count == 1 })
        let queued = ask(center, "a", agreed)
        let other = ask(center, "b", half)
        #expect(await TestWaits.untilOnMain { center.pending.count == 2 })
        agreed.on = true
        center.recheckCovered()
        #expect(await TestWaits.value(shown) == .recheck)
        #expect(await TestWaits.value(queued) == .recheck)
        #expect(center.pending.map(\.taskID) == ["b"])
        other.cancel()
        #expect(await TestWaits.value(other) == .expired)
    }
}
