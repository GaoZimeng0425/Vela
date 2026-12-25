package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.net.ConversationStream.LiveMac
import com.gaozimeng.vela.android.net.ConversationStream.SendOutcome
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** 发件箱:连不上就排着,连上按先后发;什么时候自动再发、什么时候等用户点。时间由测试推进 */
@OptIn(ExperimentalCoroutinesApi::class)
class OutboxTest {
    private val mac = LiveMac("token", "boot-1")
    private val live = MutableStateFlow<LiveMac?>(null)

    /** 每次真的发出去的那一句,与发给了哪台 Mac */
    private val sent = mutableListOf<Pair<PendingSend, LiveMac>>()
    private val saves = mutableListOf<List<PendingSend>>()
    private var answer: suspend (PendingSend) -> SendOutcome = { SendOutcome.Delivered }

    private fun TestScope.outbox() =
        Outbox(
            scope = CoroutineScope(backgroundScope.coroutineContext + UnconfinedTestDispatcher(testScheduler)),
            live = live,
            deliver = { item, to ->
                sent += item to to
                answer(item)
            },
            save = { _, items -> saves += items },
            now = { currentTime },
        )

    private val sentTexts get() = sent.map { it.first.text }

    @Test
    fun wordsSaidOfflineWaitAndGoOutInOrderOnceConnected() =
        runTest {
            val outbox = outbox()

            outbox.send("一")
            outbox.send("二")
            advanceTimeBy(60_000)
            assertEquals(listOf(SendState.Queued, SendState.Queued), outbox.pending.value.map { it.state })
            assertTrue(sent.isEmpty())

            live.value = mac

            assertEquals(listOf("一", "二"), sentTexts)
            assertTrue(outbox.pending.value.isEmpty())
        }

    /** 排了超过 10 分钟的不自动发,离线时也到点就改口;点一下才发 */
    @Test
    fun wordsThatWaitedTooLongAskFirst() =
        runTest {
            val outbox = outbox()
            outbox.send("你好")

            advanceTimeBy(Outbox.STALE_AFTER_MS + 30_000)
            assertEquals(SendState.Stale, outbox.pending.value.single().state)

            live.value = mac
            advanceTimeBy(60_000)
            assertTrue("等用户点", sent.isEmpty())

            outbox.resend(outbox.pending.value.single().requestId)

            assertEquals(listOf("你好"), sentTexts)
            assertTrue(outbox.pending.value.isEmpty())
        }

    /** 没等到回执:同一个编号自动再发,直到收下 */
    @Test
    fun aSendWithoutAReceiptIsTriedAgainWithTheSameNumber() =
        runTest {
            live.value = mac
            answer = { if (sent.size < 3) SendOutcome.Failed else SendOutcome.Delivered }
            val outbox = outbox()

            outbox.send("你好")
            assertEquals("还留着", listOf("你好"), outbox.pending.value.map { it.text })
            advanceTimeBy(60_000)

            assertEquals(3, sent.size)
            assertEquals("都是同一个编号", 1, sent.map { it.first.requestId }.toSet().size)
            assertTrue(outbox.pending.value.isEmpty())
        }

    /** Mac 只记 10 分钟:过了就不自动发(会执行两次),写明不确定;后面的接着发 */
    @Test
    fun afterTheSafeWindowItIsUnsureAndTheRestMoveOn() =
        runTest {
            live.value = mac
            answer = { if (it.text == "一") SendOutcome.Failed else SendOutcome.Delivered }
            val outbox = outbox()

            outbox.send("一")
            outbox.send("二")
            advanceTimeBy(Outbox.SAFE_RESEND_MS + 30_000)

            assertEquals(listOf("一" to SendState.Unsure), outbox.pending.value.map { it.text to it.state })
            assertEquals("二", sentTexts.last())
            val lastTry = sent.last { it.first.text == "一" }
            assertTrue("最后一次自动重发还在 Mac 记着的时候", checkNotNull(lastTry.first.firstSentAt) + 10 * 60_000 > currentTime - 60_000)

            val tries = sent.size
            advanceTimeBy(5 * 60_000)
            assertEquals("不再自动发", tries, sent.size)
        }

    /** Vela 在 Mac 上重启过:它记的编号没了,同一句再发会执行第二次。不自动发 */
    @Test
    fun aRestartedMacMakesAnUnconfirmedSendUnsure() =
        runTest {
            live.value = mac
            answer = { SendOutcome.Failed }
            val outbox = outbox()
            outbox.send("你好")
            assertEquals(1, sent.size)

            live.value = null
            live.value = mac.copy(bootId = "boot-2")
            advanceTimeBy(60_000)

            assertEquals(1, sent.size)
            assertEquals(SendState.Unsure, outbox.pending.value.single().state)

            answer = { SendOutcome.Delivered }
            outbox.resend(outbox.pending.value.single().requestId)
            assertEquals("还是原来的编号", sent[0].first.requestId, sent[1].first.requestId)
            assertTrue(outbox.pending.value.isEmpty())
        }

    /** 断线重连之后立刻再发,不等歇满 */
    @Test
    fun reconnectingCutsTheBackoffShort() =
        runTest {
            live.value = mac
            answer = { SendOutcome.Failed }
            val outbox = outbox()
            outbox.send("你好")

            live.value = null
            answer = { SendOutcome.Delivered }
            live.value = mac

            assertEquals(2, sent.size)
            assertTrue(outbox.pending.value.isEmpty())
        }

    /** Mac 没收下:字留着、带着原因,不自动再发;点重发换一个编号 */
    @Test
    fun aRejectedSendKeepsTheWordsAndTheReason() =
        runTest {
            live.value = mac
            answer = { SendOutcome.Rejected("话太长") }
            val outbox = outbox()
            outbox.send("你好")
            advanceTimeBy(60_000)

            val rejected = outbox.pending.value.single()
            assertEquals(Triple("你好", SendState.Rejected, "话太长"), Triple(rejected.text, rejected.state, rejected.reason))
            assertEquals(1, sent.size)

            answer = { SendOutcome.Delivered }
            outbox.resend(rejected.requestId)
            assertNotEquals(sent[0].first.requestId, sent[1].first.requestId)
        }

    /** 门口就被挡下的肯定没执行:还算没发出去过 */
    @Test
    fun aSendTurnedAwayAtTheDoorIsStillUnsent() =
        runTest {
            live.value = mac
            answer = { SendOutcome.NotSent }
            val outbox = outbox()

            outbox.send("你好")

            assertEquals(null, outbox.pending.value.single().firstSentAt)
            assertEquals(SendState.Queued, outbox.pending.value.single().state)
        }

    /** 发出去之前先记下「发过了」:这时应用被杀,再打开知道它可能已经送到,用同一个编号接着发 */
    @Test
    fun aSendInterruptedByTheAppDyingIsPickedUpWithItsNumber() =
        runTest {
            live.value = mac
            val dying = CompletableDeferred<SendOutcome>()
            answer = { dying.await() }
            val before = outbox()
            before.stage("token", null)
            before.send("你好")
            val saved = decodeOutbox(encodeOutbox(saves.last()))
            assertEquals(SendState.Sending, saved.single().state)
            assertEquals(0L, saved.single().firstSentAt)

            answer = { SendOutcome.Delivered }
            val after = outbox()
            after.stage("token", saved)

            assertEquals(sent[0].first.requestId, sent[1].first.requestId)
            assertTrue(after.pending.value.isEmpty())
        }

    /** 存着的排在刚说的前面 */
    @Test
    fun savedWordsComeBeforeTheOnesTypedWhileLoading() =
        runTest {
            val outbox = outbox()
            outbox.send("刚说的")

            outbox.stage("token", listOf(PendingSend("old", "上次的")))

            assertEquals(listOf("上次的", "刚说的"), outbox.pending.value.map { it.text })
            assertEquals(listOf("上次的", "刚说的"), saves.last().map { it.text })
        }

    /** 对一台 Mac 说的话不会发给另一台;换了一台就清掉 */
    @Test
    fun wordsForOneMacNeverReachAnother() =
        runTest {
            val outbox = outbox()
            outbox.stage("token", null)
            outbox.send("你好")

            live.value = LiveMac("another", "boot-9")
            advanceTimeBy(60_000)
            assertTrue(sent.isEmpty())

            outbox.forgetOthers("another")
            assertTrue(outbox.pending.value.isEmpty())
        }

    @Test
    fun aWaitingSendCanBeDiscardedButOneOnItsWayCannot() =
        runTest {
            val outbox = outbox()
            outbox.send("不发了")
            outbox.discard(outbox.pending.value.single().requestId)
            assertTrue(outbox.pending.value.isEmpty())

            live.value = mac
            answer = { CompletableDeferred<SendOutcome>().await() }
            outbox.send("在路上")
            outbox.discard(outbox.pending.value.single().requestId)
            assertEquals(SendState.Sending, outbox.pending.value.single().state)
        }
}
