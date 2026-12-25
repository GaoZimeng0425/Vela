package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.archiveOwner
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
    private val home = Pairing("token", listOf("mac:1"), "家里的 Mac")
    private val mac = LiveMac("token", "boot-1")
    private val live = MutableStateFlow<LiveMac?>(null)

    /** 每次真的发出去的那一句,与发给了哪台 Mac */
    private val sent = mutableListOf<Pair<PendingSend, LiveMac>>()

    /** 与 [sent] 一一对应:真正过去了多久(不受 [clockShift] 影响)的时候发的 */
    private val sentAt = mutableListOf<Long>()

    /** 手机的钟被拨过多少 */
    private var clockShift = 0L
    private val saves = mutableListOf<SavedOutbox>()

    /** 空间满了:存不进去,记下试过几次 */
    private var diskFull = false
    private var failedSaves = 0
    private var answer: suspend (PendingSend) -> SendOutcome = { SendOutcome.Delivered }

    private fun TestScope.outbox() =
        Outbox(
            scope = CoroutineScope(backgroundScope.coroutineContext + UnconfinedTestDispatcher(testScheduler)),
            live = live,
            deliver = { item, to ->
                sent += item to to
                sentAt += currentTime
                answer(item)
            },
            save = { _, saved ->
                if (diskFull) failedSaves += 1 else saves += saved
                !diskFull
            },
            now = { currentTime + clockShift },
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
            val triedAt = sentAt.filterIndexed { i, _ -> sentTexts[i] == "一" }
            assertTrue("自动重发过", triedAt.size > 1)
            assertTrue("最后一次自动重发还在 Mac 记着的时候", triedAt.last() - triedAt.first() <= Outbox.SAFE_RESEND_MS)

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

    /** 钟往回拨了:算出来的「过了多久」变短,可 Mac 那头照旧在忘。不能因此多发几分钟 */
    @Test
    fun turningTheClockBackStopsTheAutomaticResends() =
        runTest {
            live.value = mac
            answer = { SendOutcome.Failed }
            val outbox = outbox()
            outbox.send("你好")
            advanceTimeBy(8 * 60_000)
            val tries = sent.size

            // 还比第一次发的时候晚:光看「过了多久」是正的
            clockShift = -5 * 60_000L
            advanceTimeBy(10 * 60_000)

            assertEquals(tries, sent.size)
            assertEquals(SendState.Unsure, outbox.pending.value.single().state)

            // 之后说的不受牵连:没等到回执照样自动再发
            outbox.discard(outbox.pending.value.single().requestId)
            outbox.send("再来")
            advanceTimeBy(60_000)
            assertTrue(sentTexts.count { it == "再来" } > 1)
        }

    /** 正在路上的时候钟被拨回去,也一样 */
    @Test
    fun turningTheClockBackMidSendStopsTheAutomaticResends() =
        runTest {
            live.value = mac
            var receipt = CompletableDeferred<SendOutcome>()
            answer = { receipt.await() }
            val outbox = outbox()
            outbox.send("你好")
            advanceTimeBy(20_000)
            receipt.complete(SendOutcome.Failed)
            receipt = CompletableDeferred()
            advanceTimeBy(5_000)
            assertEquals(2, sent.size)

            clockShift = -10_000L
            receipt.complete(SendOutcome.Failed)
            advanceTimeBy(60_000)

            assertEquals(2, sent.size)
            assertEquals(SendState.Unsure, outbox.pending.value.single().state)
        }

    /** 快到 10 分钟时点了重发、回执又丢了:Mac 可能正好要忘掉这个编号,再自动发一次就会执行第二回 */
    @Test
    fun aTappedResendIsNotRepeatedAutomatically() =
        runTest {
            live.value = mac
            answer = { SendOutcome.Failed }
            val outbox = outbox()
            outbox.send("你好")
            advanceTimeBy(Outbox.SAFE_RESEND_MS + 16_000)
            assertEquals(SendState.Unsure, outbox.pending.value.single().state)
            val tries = sent.size

            outbox.resend(outbox.pending.value.single().requestId)
            assertEquals("点的这一回发出去了", tries + 1, sent.size)
            assertTrue("连接那一层也别自己重发", sent.last().first.onlyOnce)
            advanceTimeBy(20 * 60_000)

            assertEquals(tries + 1, sent.size)
            assertEquals("再等用户点", SendState.Unsure, outbox.pending.value.single().state)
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
            before.stage(home, null)
            before.send("你好")
            val saved = decodeOutbox(encodeOutbox(saves.last()))
            assertEquals(SendState.Sending, saved.items.single().state)
            assertEquals(0L, saved.items.single().firstSentAt)

            answer = { SendOutcome.Delivered }
            val after = outbox()
            after.stage(home, saved)

            assertEquals(sent[0].first.requestId, sent[1].first.requestId)
            assertTrue(after.pending.value.isEmpty())
        }

    /** 存着的排在刚说的前面 */
    @Test
    fun savedWordsComeBeforeTheOnesTypedWhileLoading() =
        runTest {
            val outbox = outbox()
            outbox.send("刚说的")

            outbox.stage(home, SavedOutbox(archiveOwner("token"), 0, listOf(PendingSend("old", "上次的"))))

            assertEquals(listOf("上次的", "刚说的"), outbox.pending.value.map { it.text })
            assertEquals(listOf("上次的", "刚说的"), saves.last().items.map { it.text })
        }

    /** 没存进去不能当存过了,不然应用一被杀话就没了:过一会儿补写。补几次还不行就歇着,下次有变化再来 */
    @Test
    fun aFailedSaveIsMadeUpLaterButNotForever() =
        runTest {
            val outbox = outbox()
            outbox.stage(home, null)
            diskFull = true
            outbox.send("一")
            assertEquals(1, failedSaves)

            diskFull = false
            advanceTimeBy(60_000)
            assertEquals(listOf("一"), saves.last().items.map { it.text })

            diskFull = true
            outbox.send("二")
            advanceTimeBy(60 * 60_000)
            val tries = failedSaves
            advanceTimeBy(60 * 60_000)
            assertEquals("不会一直试下去", tries, failedSaves)

            diskFull = false
            outbox.send("三")
            assertEquals(listOf("一", "二", "三"), saves.last().items.map { it.text })
        }

    /** 对一台 Mac 说的话不会发给另一台;换了一台就清掉 */
    @Test
    fun wordsForOneMacNeverReachAnother() =
        runTest {
            val outbox = outbox()
            outbox.stage(home, null)
            outbox.send("你好")

            live.value = LiveMac("another", "boot-9")
            advanceTimeBy(60_000)
            assertTrue(sent.isEmpty())

            outbox.forgetOthers(Pairing("another", listOf("other:1")))
            assertTrue(outbox.pending.value.isEmpty())
        }

    /** 同一台 Mac 换了令牌:没发过的等用户点;正在路上的说不准送到没有,迟到的失败也不能让它又自动发 */
    @Test
    fun rescanningTheSameMacTurnsWaitingWordsIntoTappedOnes() =
        runTest {
            val receipt = CompletableDeferred<SendOutcome>()
            answer = { receipt.await() }
            live.value = mac
            val outbox = outbox()
            outbox.stage(home, null)
            outbox.send("在路上")
            outbox.send("还排着")

            live.value = null
            outbox.forgetOthers(Pairing("token-2", home.hosts, home.macName, archiveId = home.archiveId))
            receipt.complete(SendOutcome.Failed)
            live.value = LiveMac("token-2", "boot-1")
            advanceTimeBy(60_000)

            assertEquals(listOf(SendState.Unsure, SendState.Repaired), outbox.pending.value.map { it.state })
            assertEquals(listOf("在路上"), sentTexts)
            assertEquals("记在新的配对名下", archiveOwner("token-2"), saves.last().pairedAs)
        }

    /** 关着应用的时候钟被拨回去了:存的时候几点一起存着,比得出来 */
    @Test
    fun aClockTurnedBackWhileTheAppWasClosedIsNoticed() =
        runTest {
            val waiting = PendingSend("old", "你好", createdAt = 0, firstSentAt = 0, firstSentBoot = "boot-1")
            live.value = mac
            val outbox = outbox()

            outbox.stage(home, SavedOutbox(archiveOwner("token"), seenAt = 5 * 60_000, listOf(waiting)))
            advanceTimeBy(60_000)

            assertTrue(sent.isEmpty())
            assertEquals(SendState.Unsure, outbox.pending.value.single().state)
        }

    /** 用户点了再发、发到一半应用被杀:再打开也不自动发第二回 */
    @Test
    fun aTappedResendInterruptedByTheAppDyingWaitsForAnotherTap() =
        runTest {
            val onItsWay = PendingSend("old", "你好", firstSentAt = 0, firstSentBoot = "boot-1", state = SendState.Sending, onlyOnce = true)
            live.value = mac
            val outbox = outbox()

            outbox.stage(home, SavedOutbox(archiveOwner("token"), seenAt = 0, listOf(onItsWay)))
            advanceTimeBy(60_000)

            assertTrue(sent.isEmpty())
            assertEquals(SendState.Unsure, outbox.pending.value.single().state)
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
