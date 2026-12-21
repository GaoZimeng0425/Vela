package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.net.SERVER_NOW_MS
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.net.approvalRequest
import com.gaozimeng.vela.android.net.pendingEvent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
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

        override suspend fun answer(
            requestId: String,
            decision: ApprovalDecision,
        ): ApprovalStream.AnswerOutcome {
            answers += requestId to decision
            return outcome
        }
    }

    /** 接进来的流:状态镜像过去,第一帧就有 */
    @Test
    fun attachMirrorsTheStreamState() =
        runBlocking {
            val center = ApprovalCenter(scope)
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
            val center = ApprovalCenter(scope)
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
            val center = ApprovalCenter(scope)
            val fake = FakeAnswerer()
            center.attach(fake)
            fake.state.value = fake.state.value.applyEvent(pendingEvent(approvalRequest("a")), SERVER_NOW_MS + 1)
            awaitUntil { center.state.value.pending.isNotEmpty() }

            center.detach()

            assertEquals(ApprovalState(), center.state.value)
        }

    /** 没接流的时候答不了:安静地不动 */
    @Test
    fun answeringWithoutAStreamIsQuietlyIgnored() =
        runBlocking {
            val center = ApprovalCenter(scope)

            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)

            assertEquals(0, center.answering.value.size)
        }

    /** 「始终允许」给不了:给一句提示;答完了在途标记撤掉 */
    @Test
    fun aNotOfferedAnswerShowsTheNotice() =
        runBlocking {
            val center = ApprovalCenter(scope)
            val fake = FakeAnswerer()
            fake.outcome = ApprovalStream.AnswerOutcome.NotOffered
            center.attach(fake)

            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALWAYS)
            awaitUntil { center.notice.value != null }

            assertEquals(ApprovalNotice.AlwaysNotOffered, center.notice.value)
            awaitUntil { center.answering.value.isEmpty() }
            assertEquals(1, fake.answers.size)
        }

    /** 没答上:给一句提示;结局类的两种不算事,不说话 */
    @Test
    fun deliveredAndResolvedAnswersStayQuiet() =
        runBlocking {
            val center = ApprovalCenter(scope)
            val fake = FakeAnswerer()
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
            val center = ApprovalCenter(scope)
            val fake = FakeAnswerer()
            fake.outcome = ApprovalStream.AnswerOutcome.NotOffered // 卡住一会儿再回来,制造在途窗口
            center.attach(fake)

            center.answer("a", ApprovalDecision.APPROVAL_DECISION_ALLOW)
            center.answer("a", ApprovalDecision.APPROVAL_DECISION_DENY)

            awaitUntil { center.answering.value.isEmpty() }
            assertEquals("第二个没送出去", 1, fake.answers.size)
            assertEquals(ApprovalDecision.APPROVAL_DECISION_ALLOW, fake.answers[0].second)
        }

    /** 点了提示那句:收掉 */
    @Test
    fun theNoticeIsDismissed() {
        val center = ApprovalCenter(scope)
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
