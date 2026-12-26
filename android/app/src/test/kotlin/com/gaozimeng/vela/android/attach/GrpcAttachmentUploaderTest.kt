package com.gaozimeng.vela.android.attach

import android.net.Uri
import com.gaozimeng.vela.android.chat.PendingAttachment
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.Uploaded
import com.gaozimeng.vela.android.net.AttachmentClient
import com.gaozimeng.vela.android.net.FakeAttachmentMac
import com.gaozimeng.vela.android.net.RemoteSession
import com.gaozimeng.vela.android.net.stopClientsThenServer
import io.grpc.Server
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File
import java.io.FilterInputStream
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** 草稿里的附件:选了就拷一份进私有目录、连着就传;移除、换 Mac 都清干净 */
@RunWith(RobolectricTestRunner::class)
class GrpcAttachmentUploaderTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val name = InProcessServerBuilder.generateName()
    private val mac = FakeAttachmentMac()
    private lateinit var server: Server
    private val channel by lazy { InProcessChannelBuilder.forName(name).build() }
    private val session = MutableStateFlow<RemoteSession?>(null)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val dir get() = File(tmp.root, "outgoing")

    /** 拷文件时读的流;测试换成慢的、卡住的 */
    private var reading: (File) -> InputStream = { it.inputStream() }
    private val files by lazy { AttachmentFiles(dir, open = { reading(File(it.path!!)) }, maxFileBytes = 100, maxTotalBytes = 150) }
    private val uploader by lazy {
        GrpcAttachmentUploader(
            scope = scope,
            files = files,
            client = AttachmentClient(session, macRevision = { 2 }, backoffMs = 1),
            describe = { Described(it.lastPathSegment!!, "image/png", isImage = true) },
        )
    }

    @Before
    fun start() {
        server = InProcessServerBuilder.forName(name).addService(mac).build().start()
        session.value = RemoteSession(channel, "token")
    }

    @After
    fun stop() {
        stopClientsThenServer(listOf(scope), server)
        channel.shutdownNow()
    }

    private fun pick(
        fileName: String,
        size: Int,
    ): Uri = Uri.fromFile(tmp.newFile(fileName).apply { writeBytes(ByteArray(size) { 7 }) })

    private suspend fun awaitUntil(predicate: () -> Boolean) {
        withTimeout(5_000) { while (!predicate()) delay(10) }
    }

    private val drafts get() = uploader.state.value

    private fun settled() = drafts.isNotEmpty() && drafts.none { it.state is UploadState.Uploading }

    @Test
    fun aPickedFileIsCopiedAndUploaded() =
        runBlocking {
            uploader.add(listOf(pick("a.png", 10)))
            awaitUntil { settled() }

            val draft = drafts.single()
            assertEquals(UploadState.Ready, draft.state)
            assertEquals("a.png", draft.name)
            assertEquals(draft.id, mac.uploads.single().uploadId)
            val handed = uploader.handOff(listOf(draft.id)).single()
            assertEquals("att-1", handed.attachmentId)
            assertTrue(File(handed.path).exists())

            uploader.consume(setOf(draft.id))

            assertTrue(drafts.isEmpty())
            assertTrue("交给发件箱的文件还在", File(handed.path).exists())
        }

    /** Mac 收拾过名字,重传仍报原名,拿回同一个编号 */
    @Test
    fun uploadingAgainReportsTheOriginalName() =
        runBlocking {
            mac.rename = { it.replace('$', '_') }
            uploader.add(listOf(pick("a$1.png", 10)))
            awaitUntil { settled() }
            val draft = drafts.single()
            assertEquals("a_1.png", draft.name)
            val handed = uploader.handOff(listOf(draft.id)).single()
            assertEquals("a$1.png", handed.name)
            assertEquals("a_1.png", handed.label)

            val again = uploader.upload(PendingSend("r", "", attachments = listOf(handed.copy(attachmentId = "")))) {}

            assertEquals("att-1", (again as Uploaded.Done).attachments.single().attachmentId)
        }

    @Test
    fun removingDiscardsOnTheMacAndDeletesTheCopy() =
        runBlocking {
            uploader.add(listOf(pick("a.png", 10)))
            awaitUntil { settled() }
            val id = drafts.single().id

            uploader.remove(id)
            awaitUntil { mac.discarded.isNotEmpty() }

            assertEquals(listOf(id), mac.discarded)
            awaitUntil { !File(dir, id).exists() }
        }

    /** Mac 已经存下、回执还没到就移除了:按手机的编号扔,Mac 上不留 */
    @Test
    fun removingJustBeforeTheReplyLeavesNothingOnTheMac() =
        runBlocking {
            mac.holdReplies = true
            uploader.add(listOf(pick("a.png", 10)))
            awaitUntil { mac.stagedIds.isNotEmpty() }

            uploader.remove(drafts.single().id)
            awaitUntil { mac.discarded.isNotEmpty() && mac.stagedIds.isEmpty() }

            assertTrue(drafts.isEmpty())
        }

    /** 排着的那句删掉时正传着:停传,Mac 上不留 */
    @Test
    fun releasingAnUnsentWordStopsItsUpload() =
        runBlocking {
            session.value = null
            uploader.add(listOf(pick("a.png", 10)))
            awaitUntil { settled() }
            val handed = uploader.handOff(listOf(drafts.single().id))
            session.value = RemoteSession(channel, "token")
            mac.holdReplies = true
            val upload = scope.async { uploader.upload(PendingSend("r", "看", attachments = handed)) {} }
            awaitUntil { mac.stagedIds.isNotEmpty() }

            uploader.release(handed, unsent = true)
            awaitUntil { upload.isCompleted && mac.stagedIds.isEmpty() }

            assertTrue(upload.isCancelled)
            assertEquals(listOf(handed.single().uploadId), mac.discarded)
        }

    /** 一次选多个也算合计上限:一件一件拷 */
    @Test
    fun picksMadeTogetherCannotSlipPastTheTotalCap() =
        runBlocking {
            reading = { file ->
                object : FilterInputStream(file.inputStream()) {
                    override fun read(b: ByteArray): Int {
                        Thread.sleep(100)
                        return super.read(b)
                    }
                }
            }

            uploader.add(listOf(pick("a.bin", 90), pick("b.bin", 90)))
            awaitUntil { drafts.size == 2 && settled() }

            assertEquals(1, drafts.count { it.state is UploadState.Failed })
            assertEquals(1, dir.listFiles().orEmpty().size)
        }

    @Test
    fun removingWhileStillCopyingLeavesNoFile() =
        runBlocking {
            val started = CountDownLatch(1)
            val release = CountDownLatch(1)
            reading = { file ->
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
                file.inputStream()
            }
            uploader.add(listOf(pick("a.png", 10)))
            assertTrue(started.await(5, TimeUnit.SECONDS))

            uploader.remove(drafts.single().id)
            release.countDown()
            delay(300)

            assertTrue(dir.listFiles().orEmpty().isEmpty())
        }

    private val hang = CountDownLatch(1)

    /** 名字带 stuck 的那个:交出 [first] 个字节之后再也不返回(卡住的云盘文件),关流也叫不醒 */
    private fun stuckAfter(first: Int) {
        reading = { file ->
            if (!file.name.startsWith("stuck")) {
                file.inputStream()
            } else {
                object : InputStream() {
                    var given = false

                    override fun read(): Int = -1

                    override fun read(b: ByteArray): Int {
                        if (!given && first > 0) {
                            given = true
                            return first
                        }
                        hang.await(20, TimeUnit.SECONDS)
                        return -1
                    }
                }
            }
        }
    }

    @Test
    fun aSourceThatNeverReturnsDoesNotHoldUpTheNextPick() =
        runBlocking {
            stuckAfter(first = 0)

            uploader.add(listOf(pick("stuck.bin", 1)))
            uploader.add(listOf(pick("b.bin", 50)))

            awaitUntil { drafts.size == 2 && drafts.last().state == UploadState.Ready }
            hang.countDown()
        }

    /** 卡着的那个占着的额度,移除之后马上还回来,也不留文件 */
    @Test
    fun removingAStuckPickGivesItsRoomBack() =
        runBlocking {
            stuckAfter(first = 90)
            uploader.add(listOf(pick("stuck.bin", 1)))
            val stuck = drafts.single().id
            awaitUntil { File(dir, stuck).length() == 90L }
            uploader.add(listOf(pick("b.bin", 90)))
            awaitUntil { drafts.size == 2 && drafts.last().state is UploadState.Failed }

            uploader.remove(stuck)
            awaitUntil { !File(dir, stuck).exists() }
            uploader.add(listOf(pick("c.bin", 90)))

            awaitUntil { drafts.size == 2 && drafts.last().state == UploadState.Ready }
            hang.countDown()
            delay(200)
            assertFalse(File(dir, stuck).exists())
        }

    @Test
    fun overTheLimitIsStoppedOnThePhone() =
        runBlocking {
            uploader.add(listOf(pick("big.bin", 101)))
            awaitUntil { settled() }

            assertEquals(UploadState.Failed("超过 50 MB,传不了"), drafts.single().state)
            assertTrue(mac.uploads.isEmpty())
            assertTrue(dir.listFiles().orEmpty().isEmpty())
        }

    @Test
    fun theCopiesOnThePhoneAreCapped() =
        runBlocking {
            uploader.add(listOf(pick("a.bin", 90)))
            awaitUntil { settled() }
            uploader.add(listOf(pick("b.bin", 90)))
            awaitUntil { drafts.size == 2 && settled() }

            assertTrue(drafts.last().state is UploadState.Failed)
            assertEquals(1, dir.listFiles().orEmpty().size)
        }

    @Test
    fun offlineItIsKeptAndUploadedWhenTheMessageGoesOut() =
        runBlocking {
            session.value = null
            uploader.add(listOf(pick("a.png", 10)))
            awaitUntil { settled() }
            assertEquals(UploadState.Ready, drafts.single().state)
            val handed = uploader.handOff(listOf(drafts.single().id))
            assertEquals("", handed.single().attachmentId)
            val item = PendingSend("r", "看", attachments = handed)
            assertEquals(Uploaded.Later, uploader.upload(item) {})

            session.value = RemoteSession(channel, "token")
            val done = uploader.upload(item) {} as Uploaded.Done

            assertEquals("att-1", done.attachments.single().attachmentId)
        }

    @Test
    fun leavingTheMacClearsEverything() =
        runBlocking {
            uploader.add(listOf(pick("a.png", 10)))
            awaitUntil { settled() }

            uploader.forget()

            assertTrue(drafts.isEmpty())
            awaitUntil { dir.listFiles().orEmpty().isEmpty() }
        }

    @Test
    fun sweepingKeepsWhatIsStillQueuedAndWhatIsNew() {
        dir.mkdirs()
        val queued = File(dir, "queued").apply { writeText("q") }
        val orphan = File(dir, "orphan").apply { writeText("o") }
        val fresh = File(dir, "fresh").apply { writeText("f") }
        queued.setLastModified(1_000)
        orphan.setLastModified(1_000)

        files.sweep(keep = setOf(PendingAttachment("queued", "q", path = queued.path).uploadId), before = 2_000)

        assertTrue(queued.exists() && fresh.exists())
        assertFalse(orphan.exists())
    }
}
