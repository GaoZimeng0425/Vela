package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.data.ThumbnailFetch
import com.gaozimeng.vela.android.proto.AttachmentServiceGrpc
import com.gaozimeng.vela.android.proto.ThumbnailReply
import com.gaozimeng.vela.android.proto.ThumbnailRequest
import io.grpc.CallOptions
import io.grpc.ClientCall
import io.grpc.Metadata
import io.grpc.Status
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

/**
 * 取缩略图(`AttachmentService.Thumbnail`,proto/vela/remote/v1/attachments.proto)。协程取消时在途的调用一并取消。
 * 太忙与断开按契约退避再试,最多 [ATTEMPTS] 次;旧的 Mac 没有这个服务,当作出不了。
 */
class ThumbnailClient(
    private val link: RemoteLink,
    private val retryDelayMs: Long = RETRY_DELAY_MS,
) {
    suspend fun fetch(
        id: String,
        maxEdge: Int,
    ): ThumbnailFetch {
        val request = ThumbnailRequest.newBuilder().setThumbnailId(id).setMaxEdge(maxEdge).build()
        repeat(ATTEMPTS) { attempt ->
            if (attempt > 0) delay(retryDelayMs * attempt)
            val session = link.session.value ?: return ThumbnailFetch.Unavailable
            val (status, reply) = call(session, request)
            when {
                status.isOk && reply != null -> return ThumbnailFetch.Got(reply.jpeg.toByteArray())

                status.code == Status.Code.NOT_FOUND || status.code == Status.Code.UNIMPLEMENTED -> return ThumbnailFetch.Gone

                status.code != Status.Code.RESOURCE_EXHAUSTED && status.code != Status.Code.UNAVAILABLE -> {
                    Log.w(TAG, "缩略图没取到:${status.code}")
                    return ThumbnailFetch.Unavailable
                }
            }
        }
        return ThumbnailFetch.Unavailable
    }

    private suspend fun call(
        session: RemoteSession,
        request: ThumbnailRequest,
    ): Pair<Status, ThumbnailReply?> =
        suspendCancellableCoroutine { cont ->
            val options = CallOptions.DEFAULT.withDeadlineAfter(TIMEOUT_MS, TimeUnit.MILLISECONDS)
            val call = session.newCall(AttachmentServiceGrpc.getThumbnailMethod(), options)
            call.start(
                object : ClientCall.Listener<ThumbnailReply>() {
                    private var reply: ThumbnailReply? = null

                    override fun onMessage(message: ThumbnailReply) {
                        reply = message
                    }

                    override fun onClose(
                        status: Status,
                        trailers: Metadata,
                    ) {
                        cont.resume(status to reply)
                    }
                },
                session.metadata(),
            )
            cont.invokeOnCancellation { call.cancel("不用了", null) }
            call.request(1)
            call.sendMessage(request)
            call.halfClose()
        }

    private companion object {
        const val ATTEMPTS = 3
        const val RETRY_DELAY_MS = 500L

        /** 一张最多 2 MiB,差网络上也够 */
        const val TIMEOUT_MS = 20_000L
        const val TAG = "VelaThumbnail"
    }
}
