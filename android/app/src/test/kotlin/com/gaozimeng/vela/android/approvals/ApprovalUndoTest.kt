package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.net.ApprovalStream.AnswerOutcome
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalResolved
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

private val ALLOW = ApprovalDecision.APPROVAL_DECISION_ALLOW
private val DENY = ApprovalDecision.APPROVAL_DECISION_DENY
private val ALWAYS = ApprovalDecision.APPROVAL_DECISION_ALWAYS

/** 放行后 3 秒内能撤回:到点才真的发;撤回、别处先答、过期、内容变了都不发 */
@OptIn(ExperimentalCoroutinesApi::class)
class ApprovalUndoTest {
    private class Answerer : ApprovalAnswerer {
        override val state = MutableStateFlow(ApprovalState())
        val answers = mutableListOf<Pair<String, ApprovalDecision>>()
        var outcome = AnswerOutcome.Delivered

        override suspend fun answer(
            requestId: String,
            decision: ApprovalDecision,
        ): AnswerOutcome {
            answers += requestId to decision
            return outcome
        }
    }

    private class Rig(
        val scope: TestScope,
        vararg cards: ApprovalRequest,
    ) {
        val answerer = Answerer().also { it.state.value = ApprovalState(pending = cards.toList(), serverOffsetMs = 0) }
        val center = ApprovalCenter(scope.backgroundScope, holdMs = 3_000, now = { scope.currentTime })

        init {
            center.attach(answerer)
            scope.runCurrent()
        }

        fun cards(vararg next: ApprovalRequest) {
            answerer.state.value = answerer.state.value.copy(pending = next.toList())
            scope.runCurrent()
        }

        fun pass(ms: Long) {
            scope.advanceTimeBy(ms)
            scope.runCurrent()
        }

        val shownIds get() = center.visible.value.pending.map { it.requestId }
        val heldIds get() = center.visible.value.held.map { it.card.requestId }
    }

    private fun card(
        id: String,
        command: String = "ls",
        deadline: Long = 60_000,
    ) = approvalRequest(id).toBuilder().setCommand(command).setDeadlineMs(deadline).build()

    @Test
    fun allowLeavesAtOnceButIsSentOnlyAfterThreeSeconds() =
        runTest {
            val rig = Rig(this, card("a"))

            rig.center.answer("a", ALLOW)
            rig.pass(2_900)
            assertEquals(emptyList<String>(), rig.shownIds)
            assertEquals(listOf("a"), rig.heldIds)
            assertEquals(emptyList<Any>(), rig.answerer.answers)

            rig.pass(200)
            assertEquals(listOf("a" to ALLOW), rig.answerer.answers)
            // 发出去了、结局还没从流上来:卡不闪回来
            assertEquals(emptyList<String>(), rig.shownIds)
            rig.cards()
            assertEquals(emptyList<String>(), rig.heldIds)
        }

    @Test
    fun undoPutsTheCardBackAndNothingIsSent() =
        runTest {
            val rig = Rig(this, card("a"))
            rig.center.answer("a", ALWAYS)

            rig.center.undo("a")
            rig.pass(10_000)

            assertEquals(listOf("a"), rig.shownIds)
            assertEquals(emptyList<Any>(), rig.answerer.answers)
        }

    /** 「本次一直同意」放开的比「放行」还宽,同样扣 3 秒、能撤回 */
    @Test
    fun aConversationAllowIsHeldAndUndoable() =
        runTest {
            val rig = Rig(this, card("a"))
            rig.center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION)
            rig.pass(1_000)
            assertEquals(listOf("a"), rig.heldIds)

            rig.center.undo("a")
            rig.pass(10_000)

            assertEquals(emptyList<Any>(), rig.answerer.answers)
        }

    @Test
    fun denyIsSentAtOnce() =
        runTest {
            val rig = Rig(this, card("a"))

            rig.center.answer("a", DENY)
            rig.pass(0)

            assertEquals(listOf("a" to DENY), rig.answerer.answers)
        }

    @Test
    fun flushSendsEverythingHeldRightAway() =
        runTest {
            val rig = Rig(this, card("a"), card("b"))
            rig.center.answer("a", ALLOW)
            rig.center.answer("b", ALLOW)

            rig.center.flush()
            rig.pass(0)

            assertEquals(listOf("a" to ALLOW, "b" to ALLOW), rig.answerer.answers)
            rig.pass(5_000)
            assertEquals("一张只发一次", 2, rig.answerer.answers.size)
        }

    @Test
    fun eachCardCountsItsOwnThreeSeconds() =
        runTest {
            val rig = Rig(this, card("a"), card("b"))
            rig.center.answer("a", ALLOW)
            rig.pass(2_000)
            rig.center.answer("b", ALLOW)
            rig.center.answer("a", ALLOW)

            rig.pass(1_100)
            assertEquals(listOf("a" to ALLOW), rig.answerer.answers)
            rig.pass(2_000)
            assertEquals(listOf("a" to ALLOW, "b" to ALLOW), rig.answerer.answers)
        }

    @Test
    fun answeredElsewhereWhileHeldSendsNothing() =
        runTest {
            val rig = Rig(this, card("a"))
            rig.center.answer("a", ALLOW)

            val ending = ApprovalEnding(ApprovalResolved.newBuilder().setRequestId("a").setText("已在 Mac 上拒绝").build(), 0)
            rig.answerer.state.value = ApprovalState(endings = listOf(ending))
            rig.pass(5_000)

            assertEquals(emptyList<Any>(), rig.answerer.answers)
            assertEquals(emptyList<String>(), rig.heldIds)
            assertEquals(listOf(ending), rig.center.visible.value.endings)
        }

    @Test
    fun vanishedWithoutAnEndingSaysSo() =
        runTest {
            val rig = Rig(this, card("a"))
            rig.center.answer("a", ALLOW)

            rig.cards()
            rig.pass(5_000)

            assertEquals(emptyList<Any>(), rig.answerer.answers)
            assertEquals(ApprovalNotice.Ended, rig.center.notice.value)
        }

    @Test
    fun expiredOrChangedCardIsNotSent() =
        runTest {
            val rig = Rig(this, card("a", deadline = 2_000), card("b"))
            rig.center.answer("a", ALLOW)
            rig.pass(3_100)
            assertEquals(ApprovalNotice.Expired, rig.center.notice.value)

            rig.center.answer("b", ALLOW)
            rig.cards(card("a", deadline = 2_000), card("b", command = "rm -rf /"))
            rig.pass(3_100)

            assertEquals(emptyList<Any>(), rig.answerer.answers)
            assertEquals(ApprovalNotice.Changed, rig.center.notice.value)
            assertEquals(listOf("a", "b"), rig.shownIds)
        }

    @Test
    fun failureBringsTheCardBackAndMarksItUndelivered() =
        runTest {
            val rig = Rig(this, card("a"))
            rig.answerer.outcome = AnswerOutcome.Failed
            rig.center.answer("a", ALLOW)

            rig.pass(3_100)

            assertEquals(listOf("a"), rig.shownIds)
            assertEquals(ApprovalNotice.AnswerFailed, rig.center.notice.value)
            assertEquals(setOf("a"), rig.center.undelivered.value)
            assertEquals(emptySet<String>(), rig.center.committed.value)
        }

    @Test
    fun unknownIdIsNeverAllowed() =
        runTest {
            val rig = Rig(this, card("a"))

            rig.center.answer("forged", ALLOW)
            rig.pass(5_000)

            assertEquals(null, rig.center.sendNow("forged", ALLOW))
            assertEquals(emptyList<Any>(), rig.answerer.answers)
        }

    @Test
    fun detachDropsWhatWasHeld() =
        runTest {
            val rig = Rig(this, card("a"))
            rig.center.answer("a", ALLOW)

            rig.center.detach()
            rig.pass(5_000)

            assertEquals(emptyList<Any>(), rig.answerer.answers)
            assertEquals(ApprovalState(), rig.center.visible.value)
        }
}
