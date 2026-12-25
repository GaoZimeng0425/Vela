package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.ThumbnailFetch
import com.gaozimeng.vela.android.proto.AttachmentServiceGrpc
import com.gaozimeng.vela.android.proto.ThumbnailReply
import com.gaozimeng.vela.android.proto.ThumbnailRequest
import com.google.protobuf.ByteString
import io.grpc.Server
import io.grpc.Status
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import io.grpc.stub.StreamObserver
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList

/** 取缩略图:带着编号与尺寸去问;没有这张与暂时取不到分开说;在取的太多了退避再试,次数有上限 */
class ThumbnailClientTest {
    private val name = InProcessServerBuilder.generateName()
    private val asked = CopyOnWriteArrayList<Pair<String, Int>>()

    /** 依次用掉,用完回图 */
    private val failures = CopyOnWriteArrayList<Status>()

    private val server: Server =
        InProcessServerBuilder
            .forName(name)
            .addService(
                object : AttachmentServiceGrpc.AttachmentServiceImplBase() {
                    override fun thumbnail(
                        request: ThumbnailRequest,
                        responseObserver: StreamObserver<ThumbnailReply>,
                    ) {
                        asked += request.thumbnailId to request.maxEdge
                        val failure = failures.removeFirstOrNull()
                        if (failure != null) return responseObserver.onError(failure.asRuntimeException())
                        responseObserver.onNext(ThumbnailReply.newBuilder().setJpeg(ByteString.copyFrom(byteArrayOf(7, 8))).build())
                        responseObserver.onCompleted()
                    }
                },
            ).build()
            .start()

    private val channel = InProcessChannelBuilder.forName(name).build()
    private val session = MutableStateFlow<RemoteSession?>(RemoteSession(channel, "good-token"))
    private val link =
        object : RemoteLink {
            override val state = MutableStateFlow<LinkState>(LinkState.Unpaired)
            override val session = this@ThumbnailClientTest.session

            override fun start(pairing: Pairing) {}

            override fun stop() {}
        }
    private val client = ThumbnailClient(link, retryDelayMs = 5)

    @After
    fun stop() {
        channel.shutdownNow()
        server.shutdownNow()
    }

    private fun fetch() = runBlocking { client.fetch("thumb-1", 512) }

    @Test
    fun itAsksByNumberAndSize() {
        assertArrayEquals(byteArrayOf(7, 8), (fetch() as ThumbnailFetch.Got).jpeg)
        assertEquals(listOf("thumb-1" to 512), asked)
    }

    @Test
    fun notFoundIsGoneAndAnOldMacIsGoneToo() {
        failures += Status.NOT_FOUND
        assertEquals(ThumbnailFetch.Gone, fetch())
        failures += Status.UNIMPLEMENTED
        assertEquals(ThumbnailFetch.Gone, fetch())
    }

    @Test
    fun tooManyAtOnceIsRetriedAFewTimesThenLeftForLater() {
        failures += Status.RESOURCE_EXHAUSTED
        assertArrayEquals(byteArrayOf(7, 8), (fetch() as ThumbnailFetch.Got).jpeg)

        repeat(10) { failures += Status.RESOURCE_EXHAUSTED }
        asked.clear()
        assertEquals(ThumbnailFetch.Unavailable, fetch())
        assertEquals(3, asked.size)
    }

    @Test
    fun withoutASessionNothingIsSent() {
        session.value = null

        assertEquals(ThumbnailFetch.Unavailable, fetch())
        assertEquals(0, asked.size)
    }
}
