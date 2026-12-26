package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.ConversationServiceGrpc
import com.gaozimeng.vela.android.proto.GetVersionRequest
import com.gaozimeng.vela.android.proto.HistoryReply
import com.gaozimeng.vela.android.proto.HistoryRequest
import com.gaozimeng.vela.android.proto.MetaServiceGrpc
import com.gaozimeng.vela.android.proto.OpenConversationRequest
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.SendReply
import com.gaozimeng.vela.android.proto.SendRequest
import com.gaozimeng.vela.android.proto.StopReply
import com.gaozimeng.vela.android.proto.StopRequest
import com.gaozimeng.vela.android.proto.UserInput
import com.gaozimeng.vela.android.proto.VersionReply
import com.google.protobuf.Any
import com.google.rpc.ErrorInfo
import io.grpc.Status
import io.grpc.protobuf.StatusProto
import io.grpc.stub.StreamObserver
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * 进程内的假 Mac,给对话流的测试当服务端:`scripts` 按 Open 的次数排每一次流要做的事,
 * 没排到的次挂着不回(让首条闸门或取消来收)。`openMode` 为 Unimplemented 时整个对话服务当没接上数据源。
 * 一并带着版本服务:连接靠它对上版本,会话才会发布。
 */
class FakeConversationMac : ConversationServiceGrpc.ConversationServiceImplBase() {
    enum class OpenMode {
        Scripted,

        /** 服务整个没注册的等价:调用得 UNIMPLEMENTED */
        Unimplemented,
    }

    enum class SendAnswer {
        /** 收下 */
        Ok,

        /** 不回,等客户端的截止时间 */
        Hold,

        /** 拒:参数不合法 */
        BadRequest,

        /** 收不下:服务端停机 */
        Unavailable,

        /** 附件编号用不了:ErrorInfo.metadata 里点出 att-2 */
        AttachmentGone,
    }

    enum class StopAnswer {
        Ok,

        /** 只失败第一次,之后收下 */
        FailOnce,

        /** 一直失败 */
        FailAlways,
    }

    enum class HistoryAnswer {
        Ok,

        /** 不回,等客户端的截止时间 */
        Hold,

        /** 游标认不得 */
        CursorExpired,
    }

    @Volatile
    var openMode = OpenMode.Scripted

    @Volatile
    var sendAnswer = SendAnswer.Ok

    @Volatile
    var stopAnswer = StopAnswer.Ok

    @Volatile
    var historyAnswer = HistoryAnswer.Ok

    val opens = AtomicInteger()
    val sendRequests = CopyOnWriteArrayList<SendRequest>()
    val stops = AtomicInteger()
    val historyRequests = CopyOnWriteArrayList<HistoryRequest>()

    /** 每一次 Open 要做的事(按次数) */
    val scripts = CopyOnWriteArrayList<(StreamObserver<ConversationEvent>) -> Unit>()

    /** 挂着不回的那些流,别被垃圾收走(收走会以 CANCELLED 收尾) */
    val held = CopyOnWriteArrayList<StreamObserver<ConversationEvent>>()

    override fun open(
        request: OpenConversationRequest,
        responseObserver: StreamObserver<ConversationEvent>,
    ) {
        opens.incrementAndGet()
        if (openMode == OpenMode.Unimplemented) {
            responseObserver.onError(
                Status.UNIMPLEMENTED.withDescription("unimplemented: ConversationService 没注册").asRuntimeException(),
            )
            return
        }
        val script = scripts.getOrNull(opens.get() - 1)
        if (script != null) {
            script(responseObserver)
        } else {
            held += responseObserver
        }
    }

    override fun send(
        request: SendRequest,
        responseObserver: StreamObserver<SendReply>,
    ) {
        sendRequests += request
        when (sendAnswer) {
            SendAnswer.Ok -> {
                responseObserver.onNext(SendReply.newBuilder().build())
                responseObserver.onCompleted()
            }

            SendAnswer.BadRequest ->
                responseObserver.onError(
                    Status.INVALID_ARGUMENT.withDescription("bad_request: 话是空的").asRuntimeException(),
                )

            SendAnswer.Unavailable ->
                responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没收下").asRuntimeException())

            SendAnswer.AttachmentGone -> responseObserver.onError(attachmentUnavailable())

            SendAnswer.Hold -> Unit
        }
    }

    private fun attachmentUnavailable(): Throwable {
        val info =
            ErrorInfo
                .newBuilder()
                .setReason("attachment_unavailable")
                .putMetadata("attachment_ids", "att-2")
        return StatusProto.toStatusRuntimeException(
            com.google.rpc.Status
                .newBuilder()
                .setCode(Status.Code.FAILED_PRECONDITION.value())
                .setMessage("attachment_unavailable: 过期了")
                .addDetails(Any.pack(info.build()))
                .build(),
        )
    }

    override fun stop(
        request: StopRequest,
        responseObserver: StreamObserver<StopReply>,
    ) {
        val n = stops.incrementAndGet()
        when (stopAnswer) {
            StopAnswer.Ok -> {
                responseObserver.onNext(StopReply.newBuilder().build())
                responseObserver.onCompleted()
            }

            StopAnswer.FailOnce ->
                if (n == 1) {
                    responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没停成").asRuntimeException())
                } else {
                    responseObserver.onNext(StopReply.newBuilder().build())
                    responseObserver.onCompleted()
                }

            StopAnswer.FailAlways ->
                responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没停成").asRuntimeException())
        }
    }

    override fun history(
        request: HistoryRequest,
        responseObserver: StreamObserver<HistoryReply>,
    ) {
        historyRequests += request
        when (historyAnswer) {
            HistoryAnswer.Ok -> {
                responseObserver.onNext(
                    HistoryReply
                        .newBuilder()
                        .addRows(userRow(1, "更早的一行"))
                        .setMore(false)
                        .build(),
                )
                responseObserver.onCompleted()
            }

            HistoryAnswer.Hold -> Unit

            HistoryAnswer.CursorExpired ->
                responseObserver.onError(
                    Status.FAILED_PRECONDITION.withDescription("cursor_expired: 游标认不得").asRuntimeException(),
                )
        }
    }
}

/** 假 Mac 的版本服务 */
class FakeMeta : MetaServiceGrpc.MetaServiceImplBase() {
    override fun getVersion(
        request: GetVersionRequest,
        responseObserver: StreamObserver<VersionReply>,
    ) {
        responseObserver.onNext(
            VersionReply
                .newBuilder()
                .setAppVersion("0.9.0")
                .setBuild("42")
                .setContract("vela.remote.v1")
                .setContractRevision(1)
                .build(),
        )
        responseObserver.onCompleted()
    }
}

/** 一行用户话:假 Mac 与测试共用 */
fun userRow(
    id: Long,
    text: String,
): Row = Row.newBuilder().setId(id).setUser(UserInput.newBuilder().setText(text)).build()
