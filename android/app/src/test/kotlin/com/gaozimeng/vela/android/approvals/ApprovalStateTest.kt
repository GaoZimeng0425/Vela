package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.net.SERVER_NOW_MS
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.net.pendingEvent
import com.gaozimeng.vela.android.net.resolvedEvent
import com.gaozimeng.vela.android.net.snapshotEvent
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 把放行流上的事件一条条应用在状态上的规矩(proto/vela/remote/v1/approvals.proto 的注释)。
 * 状态是纯值,归约是纯函数:每条规则一颗测试。
 */
class ApprovalStateTest {
    private val receivedAtMs = SERVER_NOW_MS + 120 // 收到时本机比 Mac 快 120 毫秒

    /** 首条整份:手里挂着的卡整份替换 */
    @Test
    fun aSnapshotReplacesEverything() {
        val before =
            ApprovalState(pending = listOf(approvalRequest("old-1"), approvalRequest("old-2")))
        val after = before.applyEvent(snapshotEvent(approvalRequest("new-1")), receivedAtMs)

        assertEquals(listOf("new-1"), after.pending.map { it.requestId })
        assertEquals(receivedAtMs - SERVER_NOW_MS, after.serverOffsetMs)
    }

    /** pending:按编号加卡,挂出先后不变 */
    @Test
    fun aPendingEventAddsACard() {
        val before = ApprovalState(pending = listOf(approvalRequest("a")))
        val after = before.applyEvent(pendingEvent(approvalRequest("b")), receivedAtMs)

        assertEquals(listOf("a", "b"), after.pending.map { it.requestId })
    }

    /** 同一张卡又推了一遍:原位替换,不挤乱挂出先后 */
    @Test
    fun aRepeatedPendingCardIsReplacedInPlace() {
        val before = ApprovalState(pending = listOf(approvalRequest("a"), approvalRequest("b", question = "旧的那句")))
        val after = before.applyEvent(pendingEvent(approvalRequest("b", question = "换过的话")), receivedAtMs)

        assertEquals(listOf("a", "b"), after.pending.map { it.requestId })
        assertEquals("换过的话", after.pending[1].question)
    }

    /** resolved:按编号撤卡,撤下的进结局展示,结局那句话与展示时刻都在 */
    @Test
    fun aResolvedEventWithdrawsTheCardAndShowsTheEnding() {
        val before = ApprovalState(pending = listOf(approvalRequest("a"), approvalRequest("b")))
        val after = before.applyEvent(resolvedEvent("a", text = "超时按拒绝"), receivedAtMs)

        assertEquals(listOf("b"), after.pending.map { it.requestId })
        assertEquals(1, after.endings.size)
        assertEquals("超时按拒绝", after.endings[0].resolved.text)
        assertEquals(receivedAtMs, after.endings[0].shownAtMs)
    }

    /** resolved:手里没有这张卡(别处先答完、快照还没到)就忽略,不出结局 */
    @Test
    fun aResolvedEventForAnUnknownCardIsIgnored() {
        val before = ApprovalState(pending = listOf(approvalRequest("a")))
        val after = before.applyEvent(resolvedEvent("nope"), receivedAtMs)

        assertEquals(listOf("a"), after.pending.map { it.requestId })
        assertEquals(0, after.endings.size)
    }

    /** 每条事件都带 Mac 时刻:校正跟着最近一条走(KIND_NOT_SET 也更) */
    @Test
    fun theOffsetFollowsTheLatestEvent() {
        var state = ApprovalState(serverOffsetMs = 5)
        state = state.applyEvent(pendingEvent(approvalRequest("a"), serverTimeMs = SERVER_NOW_MS), receivedAtMs)
        assertEquals(120L, state.serverOffsetMs)

        state = state.applyEvent(
            pendingEvent(approvalRequest("b"), serverTimeMs = SERVER_NOW_MS + 1_000),
            receivedAtMs + 1_000,
        )
        assertEquals(120L, state.serverOffsetMs)
    }

    /** 到点撤结局:撤的还是原来那条才撤;结局撤掉后挂着的卡不受影响 */
    @Test
    fun expiringDropsOnlyThatEnding() {
        val first = ApprovalEnding(resolvedEvent("a", text = "第一句").resolved, shownAtMs = 1)
        val second = ApprovalEnding(resolvedEvent("b", text = "第二句").resolved, shownAtMs = 2)
        val state = ApprovalState(pending = listOf(approvalRequest("a")), endings = listOf(first, second))

        val after = state.expireEnding(first)

        assertEquals(listOf(second), after.endings)
        assertEquals(listOf("a"), after.pending.map { it.requestId })
    }

    /** 剩余时间:按分向上取整;过时限说「剩不到 1 分」 */
    @Test
    fun remainingTextRoundsUpToMinutes() {
        // Mac 现在是 SERVER_NOW_MS,时限 30 分钟后;本机快 120 毫秒,校正后剩余正好 30 分
        val deadline = SERVER_NOW_MS + 30 * 60_000L
        assertEquals("剩 30 分", approvalRemainingText(deadline, 120, SERVER_NOW_MS + 120))

        // 少 1 毫秒也向上取整到 30 分
        assertEquals("剩 30 分", approvalRemainingText(deadline - 1, 120, SERVER_NOW_MS + 120))

        // 59 秒算 1 分
        assertEquals("剩 1 分", approvalRemainingText(SERVER_NOW_MS + 59_000, 0, SERVER_NOW_MS))

        // 过了时限(结局还没从流上来)
        assertEquals("剩不到 1 分", approvalRemainingText(SERVER_NOW_MS - 1, 0, SERVER_NOW_MS))

        // 一个半小时往上带小时
        assertEquals("剩 1 小时 30 分", approvalRemainingText(SERVER_NOW_MS + 90 * 60_000L, 0, SERVER_NOW_MS))
    }

    /** 假钟没对上也不出负数句:校正后的剩余按 Mac 时刻算 */
    @Test
    fun remainingTextUsesTheServerClock() {
        // 本机比 Mac 慢 5 秒(serverOffsetMs = -5_000):本机时刻减校正得 Mac 时刻
        val deadline = SERVER_NOW_MS + 10 * 60_000L
        assertEquals("剩 10 分", approvalRemainingText(deadline, -5_000, SERVER_NOW_MS - 5_000))
    }
}
