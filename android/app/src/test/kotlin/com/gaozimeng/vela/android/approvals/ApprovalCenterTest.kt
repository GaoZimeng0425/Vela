package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.net.SERVER_NOW_MS
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.net.pendingEvent
import com.gaozimeng.vela.android.proto.ApprovalDecision
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 放行中心:界面与放行流之间只有这一个面。状态镜像接进来的流,回答经它送出;
 * 流撤了回到空状态;回答的错翻成给用户看的一句。
 */
class ApprovalCenterTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    @After
    fun tearDown() {
        scope.cancel()
    }

    /** 什么都不做的替身:记下每次回答,状态从外面喂 */
    private class FakeAnswerer : ApprovalAnswerer {
        override val state = MutableStateFlow(ApprovalState())
        val answers = CopyOnWriteArrayList<Pair<String, ApprovalDecision>>()
        var outcome: ApprovalStream.AnswerOutcome = ApprovalStream.AnswerOutcome.Delivered

        /** 放开之前回答一直在途;平时是放开的 */
        var held = CompletableDeferred(Unit)

        override suspend fun answer(
            requestId: String,
            decision: ApprovalDecision,
        ): ApprovalStream.AnswerOutcome {
            answers += requestId to decision
            held.await()
            return outcome
        }
    }

    /** 手里有一张卡「a」在等的替身 */
    private fun waiting() = FakeAnswerer().apply { state.value = ApprovalState(pending = listOf(approvalRequest("a"))) }

    /** 接进来的流:状态镜像过去,第一帧就有 */
    @Test
    fun attachMirrorsTheStreamState() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = FakeAnswerer()
            fake.state.value =
                fake.state.value.applyEvent(pendingEvent(approvalRequest("a")), SERVER_NOW_MS + 1)
            center.attach(fake)

            awaitUntil { center.state.value.pending.map { it.requestId } == listOf("a") }

            assertEquals(listOf("a"), center.state.value.pending.map { it.requestId })
        }

    /** 流换了:镜像跟着新的走,旧的不再来 */
    @Test
    fun aNewAttachReplacesTheOldMirror() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val first = FakeAnswerer()
            val second = FakeAnswerer()
            center.attach(first)
            center.detach()
            center.attach(second)
            first.state.value = first.state.value.applyEvent(pendingEvent(approvalRequest("old")), SERVER_NOW_MS + 1)

            second.state.value = second.state.value.applyEvent(pendingEvent(approvalRequest("new")), SERVER_NOW_MS + 1)

            awaitUntil { center.state.value.pending.map { it.requestId } == listOf("new") }
            delay(100)
            assertEquals("旧的流撤了就不来", listOf("new"), center.state.value.pending.map { it.requestId })
        }

    /** 流撤了(解除配对、服务停了):回到空状态 */
    @Test
    fun detachResetsToEmpty() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = FakeAnswerer()
            center.attach(fake)
            fake.state.value = fake.state.value.applyEvent(pendingEvent(approvalRequest("a")), SERVER_NOW_MS + 1)
            awaitUntil { center.state.value.pending.isNotEmpty() }

            center.detach()

            assertEquals(ApprovalState(), center.state.value)
        }

    /** 流撤了,没答上的那句跟着收:不留到下次配对后冒出来 */
    @Test
    fun detachTakesTheNoticeAway() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = waiting()
            fake.outcome = ApprovalStream.AnswerOutcome.Failed
            center.attach(fake)
            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)
            awaitUntil { center.notice.value != null }

            center.detach()

            assertNull(center.notice.value)
        }

    /** 撤流时还在途的那一个,晚到的失败不说:那是上一条流的事 */
    @Test
    fun aFailureThatArrivesAfterDetachStaysQuiet() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = waiting()
            fake.outcome = ApprovalStream.AnswerOutcome.Failed
            fake.held = CompletableDeferred()
            center.attach(fake)
            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)
            awaitUntil { fake.answers.isNotEmpty() }

            center.detach()
            center.attach(FakeAnswerer())
            fake.held.complete(Unit)

            awaitUntil { center.answering.value.isEmpty() }
            assertNull(center.notice.value)
        }

    /** 没接流的时候答不了:安静地不动 */
    @Test
    fun answeringWithoutAStreamIsQuietlyIgnored() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)

            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)

            assertEquals(0, center.answering.value.size)
        }

    /** 「始终允许」给不了:给一句提示;答完了在途标记撤掉 */
    @Test
    fun aNotOfferedAnswerShowsTheNotice() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = waiting()
            fake.outcome = ApprovalStream.AnswerOutcome.NotOffered
            center.attach(fake)

            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALWAYS)
            awaitUntil { center.notice.value != null }

            assertEquals(ApprovalNotice.AlwaysNotOffered, center.notice.value)
            awaitUntil { center.answering.value.isEmpty() }
            assertEquals(1, fake.answers.size)
        }

    /** 「本次一直同意」给不了:同样给一句提示 */
    @Test
    fun aRefusedConversationAnswerShowsItsOwnNotice() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = waiting()
            fake.outcome = ApprovalStream.AnswerOutcome.ConversationNotOffered
            center.attach(fake)

            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION)
            awaitUntil { center.notice.value != null }

            assertEquals(ApprovalNotice.ConversationNotOffered, center.notice.value)
        }

    /** 没答上:给一句提示;结局类的两种不算事,不说话 */
    @Test
    fun deliveredAndResolvedAnswersStayQuiet() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = waiting()
            center.attach(fake)

            fake.outcome = ApprovalStream.AnswerOutcome.Delivered
            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)
            awaitUntil { center.answering.value.isEmpty() }

            fake.outcome = ApprovalStream.AnswerOutcome.Resolved
            center.answer("a", ApprovalDecision.APPROVAL_DECISION_DENY)
            awaitUntil { center.answering.value.isEmpty() }

            delay(100)
            assertNull(center.notice.value)
        }

    /** 同一张卡一次只有一个答在途:第二个调用不送出去 */
    @Test
    fun aSecondAnswerForTheSameCardDoesNotGoOut() =
        runBlocking {
            val center = ApprovalCenter(scope, holdMs = 0)
            val fake = waiting()
            fake.held = CompletableDeferred() // 扣住第一个,第二个来时它一定还在途
            center.attach(fake)

            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)
            center.answer("a", ApprovalDecision.APPROVAL_DECISION_DENY)
            fake.held.complete(Unit)

            awaitUntil { center.answering.value.isEmpty() }
            assertEquals("第二个没送出去", 1, fake.answers.size)
            assertEquals(ApprovalDecision.APPROVAL_DECISION_ALLOW, fake.answers[0].second)
        }

    /** 点了提示那句:收掉 */
    @Test
    fun theNoticeIsDismissed() {
        val center = ApprovalCenter(scope, holdMs = 0)
        center.dismissNotice()
        assertNull(center.notice.value)
    }

    private suspend fun awaitUntil(
        timeoutMs: Long = 5_000,
        predicate: () -> Boolean,
    ) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}
