package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.AttachmentServiceGrpc
import com.gaozimeng.vela.android.proto.DiscardReply
import com.gaozimeng.vela.android.proto.DiscardRequest
import com.gaozimeng.vela.android.proto.UploadReply
import com.gaozimeng.vela.android.proto.UploadRequest
import io.grpc.Status
import io.grpc.stub.StreamObserver
import java.io.ByteArrayOutputStream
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
                responseObserver.onNext(
                    UploadReply
                        .newBuilder()
                        .setAttachmentId("att-${uploads.size}")
                        .setName(received.name)
                        .build(),
                )
                responseObserver.onCompleted()
            }
        }

    override fun discard(
        request: DiscardRequest,
        responseObserver: StreamObserver<DiscardReply>,
    ) {
        discarded += request.attachmentId
        responseObserver.onNext(DiscardReply.getDefaultInstance())
        responseObserver.onCompleted()
    }
}
