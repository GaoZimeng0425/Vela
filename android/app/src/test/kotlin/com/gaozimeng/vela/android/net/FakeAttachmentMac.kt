package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.AttachmentServiceGrpc
import com.gaozimeng.vela.android.proto.DiscardReply
import com.gaozimeng.vela.android.proto.DiscardRequest
import com.gaozimeng.vela.android.proto.UploadReply
import com.gaozimeng.vela.android.proto.UploadRequest
import io.grpc.Status
import io.grpc.stub.StreamObserver
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/** 进程内的假 Mac 的附件服务:收到的每一件都记下来;[failures] 里排着的错按次序回给头几次上传 */
class FakeAttachmentMac : AttachmentServiceGrpc.AttachmentServiceImplBase() {
    class Received(
        val uploadId: String,
        val name: String,
        val size: Long,
    ) {
        val bytes = ByteArrayOutputStream()
        val chunkSizes = CopyOnWriteArrayList<Int>()
    }

    /** 「状态码 + 冒号带原因的 message」,一次上传用掉一个 */
    val failures = ConcurrentLinkedQueue<Status>()
    val uploads = CopyOnWriteArrayList<Received>()
    val discarded = CopyOnWriteArrayList<String>()

    /** 客户端照常收尾过几回 */
    val completed = AtomicInteger()

    /** Mac 收拾名字 */
    var rename: (String) -> String = { it }

    /** true = 收完存下了,回执扣着不给 */
    var holdReplies = false

    val stagedIds: Set<String> get() = staged.keys

    /** 传好还没发的:client_upload_id → (头里报的名字与大小, 回过的编号) */
    private val staged = ConcurrentHashMap<String, Pair<Pair<String, Long>, String>>()

    override fun upload(responseObserver: StreamObserver<UploadReply>): StreamObserver<UploadRequest> =
        object : StreamObserver<UploadRequest> {
            private var current: Received? = null
            private var done = false

            override fun onNext(value: UploadRequest) {
                if (done) return
                if (value.hasHeader()) {
                    val header = value.header
                    current = Received(header.clientUploadId, header.name, header.sizeBytes).also { uploads += it }
                    failures.poll()?.let {
                        done = true
                        responseObserver.onError(it.asRuntimeException())
                        return
                    }
                    // 上一次传完了、还没发出:名字与大小一致就直接回原编号,不再收块
                    val before = staged[header.clientUploadId] ?: return
                    done = true
                    if (before.first == header.name to header.sizeBytes) {
                        reply(responseObserver, before.second, header.name)
                    } else {
                        responseObserver.onError(Status.INVALID_ARGUMENT.withDescription("bad_request: 与上一次对不上").asRuntimeException())
                    }
                } else {
                    current?.chunkSizes?.add(value.chunk.size())
                    current?.bytes?.write(value.chunk.toByteArray())
                }
            }

            override fun onError(t: Throwable) = Unit

            override fun onCompleted() {
                completed.incrementAndGet()
                val received = current ?: return
                if (done) return
                val id = "att-${uploads.size}"
                staged[received.uploadId] = (received.name to received.size) to id
                if (!holdReplies) reply(responseObserver, id, received.name)
            }
        }

    private fun reply(
        observer: StreamObserver<UploadReply>,
        id: String,
        name: String,
    ) {
        observer.onNext(UploadReply.newBuilder().setAttachmentId(id).setName(rename(name)).build())
        observer.onCompleted()
    }

    override fun discard(
        request: DiscardRequest,
        responseObserver: StreamObserver<DiscardReply>,
    ) {
        discarded += request.clientUploadId
        staged.remove(request.clientUploadId)
        responseObserver.onNext(DiscardReply.getDefaultInstance())
        responseObserver.onCompleted()
    }
}
