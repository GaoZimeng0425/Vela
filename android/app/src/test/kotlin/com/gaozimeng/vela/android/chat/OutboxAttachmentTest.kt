package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.net.ConversationStream.LiveMac
import com.gaozimeng.vela.android.net.ConversationStream.SendOutcome
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** 带附件的话:先传齐再发;编号失效重传后用原来的编号再发;用不着的拷贝要放掉 */
@OptIn(ExperimentalCoroutinesApi::class)
class OutboxAttachmentTest {
    private val live = MutableStateFlow<LiveMac?>(LiveMac("token", "boot-1"))
    private val sent = mutableListOf<PendingSend>()
    private val saves = mutableListOf<SavedOutbox>()
    private var answer: (PendingSend) -> SendOutcome = { SendOutcome.Delivered }

    private val files =
        object : OutboxAttachments {
            var uploads = 0
            var refusal: Uploaded? = null
            val released = mutableListOf<Pair<List<String>, Boolean>>()

            override suspend fun upload(item: PendingSend): Uploaded {
                refusal?.let { return it }
                val done =
                    item.attachments.map {
                        if (it.attachmentId.isNotEmpty()) it else it.copy(attachmentId = "att-${++uploads}")
                    }
                return Uploaded.Done(done)
            }

            override fun release(
                attachments: List<PendingAttachment>,
                unsent: Boolean,
            ) {
                if (attachments.isNotEmpty()) released += attachments.map { it.uploadId } to unsent
            }
        }

    private val photo = PendingAttachment("u1", "a.png", isImage = true, path = "/x/u1")

    private fun TestScope.outbox() =
        Outbox(
            scope = CoroutineScope(backgroundScope.coroutineContext + UnconfinedTestDispatcher(testScheduler)),
            live = live,
            deliver = { item, _ ->
                sent += item
                answer(item)
            },
            save = { _, saved ->
                saves += saved
                true
            },
            now = { testScheduler.currentTime },
            files = files,
        )

    private fun ids(item: PendingSend) = item.attachments.map { it.attachmentId }

    @Test
    fun attachmentsAreUploadedBeforeTheWordsGoOutAndThenReleased() =
        runTest {
            val outbox = outbox()

            outbox.send("", listOf(photo))

            assertEquals(listOf("att-1"), ids(sent.single()))
            assertEquals(listOf(listOf("u1") to false), files.released)
            assertTrue(outbox.pending.value.isEmpty())
        }

    @Test
    fun unusableNumbersAreUploadedAgainAndSentUnderTheSameRequestId() =
        runTest {
            answer = { if (sent.size == 1) SendOutcome.AttachmentsGone(setOf("att-1")) else SendOutcome.Delivered }
            val outbox = outbox()

            outbox.send("看", listOf(photo))

            assertEquals(listOf(listOf("att-1"), listOf("att-2")), sent.map(::ids))
            assertEquals(sent[0].requestId, sent[1].requestId)
            assertTrue(outbox.pending.value.isEmpty())
        }

    /** 只重传点名的那几个,次序不变 */
    @Test
    fun onlyTheNamedNumbersAreUploadedAgainInPlace() =
        runTest {
            answer = { if (sent.size == 1) SendOutcome.AttachmentsGone(setOf("att-1")) else SendOutcome.Delivered }
            val outbox = outbox()

            outbox.send("看", listOf(photo, PendingAttachment("u2", "b.pdf", path = "/x/u2")))

            assertEquals(listOf(listOf("att-1", "att-2"), listOf("att-3", "att-2")), sent.map(::ids))
        }

    @Test
    fun uploadingAgainIsBounded() =
        runTest {
            answer = { SendOutcome.AttachmentsGone(emptySet()) }
            val outbox = outbox()

            outbox.send("看", listOf(photo))

            assertEquals(Outbox.MAX_REUPLOADS + 1, sent.size)
            assertEquals(SendState.Rejected, outbox.pending.value.single().state)

            answer = { SendOutcome.Delivered }
            outbox.resend(outbox.pending.value.single().requestId)

            assertTrue("重发带得上附件", sent.last().attachments.single().attachmentId.isNotEmpty())
            assertTrue(sent.last().requestId != sent.first().requestId)
        }

    @Test
    fun aRefusedUploadSaysWhyAndSendsNothing() =
        runTest {
            files.refusal = Uploaded.Refused("a.png:满了")
            val outbox = outbox()

            outbox.send("看", listOf(photo))

            val item = outbox.pending.value.single()
            assertEquals(SendState.Rejected, item.state)
            assertEquals("a.png:满了", item.reason)
            assertTrue(sent.isEmpty())

            outbox.discard(item.requestId)
            assertEquals(listOf(listOf("u1") to true), files.released)
        }

    @Test
    fun anUploadThatCannotHappenNowWaitsAndNeverCountsAsSent() =
        runTest {
            files.refusal = Uploaded.Later
            val outbox = outbox()

            outbox.send("看", listOf(photo))
            advanceTimeBy(Outbox.STALE_AFTER_MS + 60_000)

            val item = outbox.pending.value.single()
            assertEquals(SendState.Stale, item.state)
            assertEquals(null, item.firstSentAt)
            assertTrue(sent.isEmpty())
        }

    @Test
    fun attachmentsSurviveARestart() =
        runTest {
            live.value = null
            val outbox = outbox()
            outbox.stage(com.gaozimeng.vela.android.data.Pairing("token", listOf("mac:1"), "家"), null)

            outbox.send("看", listOf(photo))

            assertEquals(listOf(photo), decodeOutbox(encodeOutbox(saves.last())).items.single().attachments)
        }
}
