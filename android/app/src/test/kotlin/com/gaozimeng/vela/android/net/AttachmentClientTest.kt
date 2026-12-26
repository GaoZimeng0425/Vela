package com.gaozimeng.vela.android.net

import io.grpc.Server
import io.grpc.Status
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** 上传的传法与重试规矩(attachments.proto、common.proto 错误表),对着进程内的假 Mac */
class AttachmentClientTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val name = InProcessServerBuilder.generateName()
    private val mac = FakeAttachmentMac()
    private lateinit var server: Server
    private val channel by lazy { InProcessChannelBuilder.forName(name).build() }
    private val session = MutableStateFlow<RemoteSession?>(null)
    private var revision: Int? = 2
    private val client by lazy {
        AttachmentClient(session = session, macRevision = { revision }, backoffMs = 1, maxBackoffMs = 4)
    }

    @Before
    fun start() {
        server = InProcessServerBuilder.forName(name).addService(mac).build().start()
        session.value = RemoteSession(channel, "token")
    }

    @After
    fun stop() {
        channel.shutdownNow()
        server.shutdownNow()
    }

    private fun source(bytes: ByteArray): UploadSource {
        val file = File(tmp.root, "u1").apply { writeBytes(bytes) }
        return UploadSource("u1", "报价单.pdf", "application/pdf", file)
    }

    private fun failure(
        status: Status,
        message: String,
    ) = status.withDescription(message)

    @Test
    fun sendsAHeaderThenChunksOfAtMost256KiB() =
        runBlocking {
            val bytes = ByteArray(600 * 1024) { (it % 251).toByte() }
            val progress = mutableListOf<Float>()

            val result = client.upload(source(bytes)) { progress += it }

            assertEquals(UploadResult.Done("att-1", "报价单.pdf"), result)
            val received = mac.uploads.single()
            assertEquals("u1", received.uploadId)
            assertEquals(bytes.size.toLong(), received.size)
            assertArrayEquals(bytes, received.bytes.toByteArray())
            assertTrue(received.chunkSizes.all { it <= 256 * 1024 })
            assertEquals(1f, progress.last(), 0.001f)
        }

    @Test
    fun aStalledUploadStartsOverWithTheSameId() =
        runBlocking {
            mac.failures += failure(Status.UNAVAILABLE, "upload_stalled: 太慢")

            val result = client.upload(source(byteArrayOf(1, 2, 3))) {}

            assertTrue(result is UploadResult.Done)
            assertEquals(listOf("u1", "u1"), mac.uploads.map { it.uploadId })
        }

    @Test
    fun tooManyRequestsBacksOffAndTriesAgain() =
        runBlocking {
            repeat(4) { mac.failures += failure(Status.RESOURCE_EXHAUSTED, "too_many_requests: 忙") }

            assertTrue(client.upload(source(byteArrayOf(1))) {} is UploadResult.Done)
            assertEquals(5, mac.uploads.size)
        }

    @Test
    fun retriesAreBounded() =
        runBlocking {
            repeat(20) { mac.failures += failure(Status.UNAVAILABLE, "upload_stalled: 太慢") }

            assertEquals(UploadResult.Later, client.upload(source(byteArrayOf(1))) {})
            assertEquals(3, mac.uploads.size)
        }

    @Test
    fun refusalsAreNotRetriedAndKeepTheReason() =
        runBlocking {
            mac.failures += failure(Status.RESOURCE_EXHAUSTED, "attachment_space_full: 待发的附件满了")
            assertEquals(UploadResult.Refused("待发的附件满了"), client.upload(source(byteArrayOf(1))) {})
            mac.failures += failure(Status.INVALID_ARGUMENT, "bad_request: 文件是空的")
            assertEquals(UploadResult.Refused("文件是空的"), client.upload(source(byteArrayOf(1))) {})
            mac.failures += failure(Status.ABORTED, "upload_superseded: 另开了一次")
            assertEquals(UploadResult.Superseded, client.upload(source(byteArrayOf(1))) {})
            assertEquals(3, mac.uploads.size)
        }

    @Test
    fun anOldMacOrNoSessionSendsNothing() =
        runBlocking {
            revision = 1
            assertEquals(UploadResult.Refused(OLD_MAC_HINT), client.upload(source(byteArrayOf(1))) {})
            revision = 2
            session.value = null
            assertEquals(UploadResult.Later, client.upload(source(byteArrayOf(1))) {})
            assertTrue(mac.uploads.isEmpty())
        }

    /** 读到一半出错、用户移除:取消那次上传,不能照常收尾(Mac 会把半截当成传完) */
    @Test
    fun aReadErrorCancelsInsteadOfFinishing() =
        runBlocking {
            val half =
                object : InputStream() {
                    var reads = 0

                    override fun read(): Int = -1

                    override fun read(b: ByteArray): Int = if (reads++ == 0) b.size else throw IOException("坏了")
                }

            val result = client.upload(source(ByteArray(1024 * 1024)).copy(open = { half })) {}

            assertTrue(result is UploadResult.Refused)
            delay(200)
            assertEquals(0, mac.completed.get())
        }

    /** 打不开也是手机上读不到,不当网络不好重试 */
    @Test
    fun aFileThatCannotBeOpenedIsNotRetried() =
        runBlocking {
            var opened = 0
            val closed = source(byteArrayOf(1)).copy(open = { throw IOException("第 ${++opened} 次没权限") })

            val result = client.upload(closed) {}

            assertEquals(UploadResult.Refused("手机上这个文件读不到了,要再选一次"), result)
            assertEquals(1, opened)
        }

    @Test
    fun removingMidUploadCancelsInsteadOfFinishing() =
        runBlocking {
            val reading = CountDownLatch(1)
            val release = CountDownLatch(1)
            val stuck =
                object : InputStream() {
                    var reads = 0

                    override fun read(): Int = -1

                    override fun read(b: ByteArray): Int {
                        if (reads++ == 0) return b.size
                        reading.countDown()
                        release.await(5, TimeUnit.SECONDS)
                        return -1
                    }
                }
            val job = launch(Dispatchers.Default) { client.upload(source(ByteArray(1024 * 1024)).copy(open = { stuck })) {} }
            assertTrue(reading.await(5, TimeUnit.SECONDS))

            job.cancel()
            release.countDown()
            job.join()

            delay(200)
            assertEquals(0, mac.completed.get())
        }

    /** Mac 早就存下了,不等收完就回成功:写端那头的动静不算失败 */
    @Test
    fun anEarlyReplyIsASuccess() =
        runBlocking {
            val big = source(ByteArray(4 * 1024 * 1024))
            val first = client.upload(big) {} as UploadResult.Done

            repeat(5) { assertEquals(first, client.upload(big) {}) }
        }

    @Test
    fun anOverlongNameIsCutToFitKeepingTheSuffix() =
        runBlocking {
            val name = "长".repeat(2_000) + ".pdf"

            client.upload(source(byteArrayOf(1)).copy(name = name, mimeType = "x/" + "y".repeat(300))) {}

            val sent = mac.uploads.single().name
            assertTrue(sent.toByteArray().size <= 4096 && sent.endsWith(".pdf") && sent.startsWith("长长"))
        }

    @Test
    fun discardTellsTheMac() =
        runBlocking {
            client.discard("att-9")

            assertEquals(listOf("att-9"), mac.discarded)
        }
}
