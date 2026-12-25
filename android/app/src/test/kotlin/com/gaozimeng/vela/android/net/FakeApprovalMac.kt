package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.AnswerApprovalReply
import com.gaozimeng.vela.android.proto.AnswerApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalEvent
import com.gaozimeng.vela.android.proto.ApprovalOutcome
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalResolved
import com.gaozimeng.vela.android.proto.ApprovalServiceGrpc
import com.gaozimeng.vela.android.proto.ApprovalSnapshot
import com.gaozimeng.vela.android.proto.WatchApprovalsRequest
import io.grpc.Status
import io.grpc.stub.StreamObserver
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * 进程内的假 Mac,给放行流与放行服务的测试当服务端:`scripts` 按 Watch 的次数排每一次流要做的事,
 * 没排到的次挂着不回(让首条闸门或取消来收)。`watchMode` 为 Unimplemented 时整个放行服务当没接上数据源。
 * 版本服务([FakeMeta])在测试里一并注册:连接靠它对上版本,会话才会发布。
 */
class FakeApprovalMac : ApprovalServiceGrpc.ApprovalServiceImplBase() {
    enum class WatchMode {
        Scripted,

        /** 服务整个没注册的等价:调用得 UNIMPLEMENTED */
        Unimplemented,
    }

    enum class AnswerMode {
        /** 收下 */
        Ok,

        /** `approval_resolved`:别处先答了 */
        ResolvedElsewhere,

        /** `always_not_offered`:这次没有可记的范围 */
        AlwaysNotOffered,

        /** `conversation_not_offered`:这张卡给不了「本次一直同意」 */
        ConversationNotOffered,

        /** `bad_request`:参数不合法 */
        BadRequest,

        /** 收不下:服务端停机 */
        Unavailable,

        /** 不回,等客户端的截止时间 */
        Hold,
    }

    @Volatile
    var watchMode = WatchMode.Scripted

    @Volatile
    var answerMode = AnswerMode.Ok

    val watches = AtomicInteger()
    val answerRequests = CopyOnWriteArrayList<AnswerApprovalRequest>()

    /** 每一次 Watch 要做的事(按次数) */
    val scripts = CopyOnWriteArrayList<(StreamObserver<ApprovalEvent>) -> Unit>()

    /** 挂着不回的那些流,别被垃圾收走(收走会以 CANCELLED 收尾) */
    val held = CopyOnWriteArrayList<StreamObserver<ApprovalEvent>>()

    override fun watch(
        request: WatchApprovalsRequest,
        responseObserver: StreamObserver<ApprovalEvent>,
    ) {
        watches.incrementAndGet()
        if (watchMode == WatchMode.Unimplemented) {
            responseObserver.onError(
                Status.UNIMPLEMENTED.withDescription("unimplemented: ApprovalService 没注册").asRuntimeException(),
            )
            return
        }
        val script = scripts.getOrNull(watches.get() - 1)
        if (script != null) {
            script(responseObserver)
        } else {
            held += responseObserver
        }
    }

    override fun answer(
        request: AnswerApprovalRequest,
        responseObserver: StreamObserver<AnswerApprovalReply>,
    ) {
        answerRequests += request
        when (answerMode) {
            AnswerMode.Ok -> {
                responseObserver.onNext(AnswerApprovalReply.newBuilder().build())
                responseObserver.onCompleted()
            }

            AnswerMode.ResolvedElsewhere ->
                responseObserver.onError(
                    Status.ABORTED.withDescription("approval_resolved: 已结束").asRuntimeException(),
                )

            AnswerMode.AlwaysNotOffered ->
                responseObserver.onError(
                    Status.FAILED_PRECONDITION.withDescription("always_not_offered: 说不清范围").asRuntimeException(),
                )

            AnswerMode.ConversationNotOffered ->
                responseObserver.onError(
                    Status.FAILED_PRECONDITION.withDescription("conversation_not_offered: 没有这一项").asRuntimeException(),
                )

            AnswerMode.BadRequest ->
                responseObserver.onError(
                    Status.INVALID_ARGUMENT.withDescription("bad_request: 参数不合法").asRuntimeException(),
                )

            AnswerMode.Unavailable ->
                responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没收下").asRuntimeException())

            AnswerMode.Hold -> Unit
        }
    }
}

/** 一张在等的放行卡:假 Mac 与测试共用(编号 `id`,挂出后 [deadlineInMs] 到时限) */
fun approvalRequest(
    id: String,
    task: String = "任务-$id",
    question: String = "问的话-$id",
    command: String = "",
    alwaysScope: String? = null,
    deadlineInMs: Long = 30 * 60 * 1000L,
    createdAtMs: Long = 1_000L,
): ApprovalRequest {
    val builder =
        ApprovalRequest
            .newBuilder()
            .setRequestId(id)
            .setTaskId("task-$id")
            .setTaskInstruction(task)
            .setTaskKind("kind-$id")
            .setQuestion(question)
            .setCreatedAtMs(createdAtMs)
            .setDeadlineMs(createdAtMs + deadlineInMs)
    if (command.isNotEmpty()) builder.setCommand(command)
    alwaysScope?.let { builder.setAlwaysScope(it) }
    return builder.build()
}

/** 一条整份:此刻在等的全部(按挂出先后) */
fun snapshotEvent(
    vararg cards: ApprovalRequest,
    serverTimeMs: Long = SERVER_NOW_MS,
): ApprovalEvent =
    ApprovalEvent
        .newBuilder()
        .setSnapshot(ApprovalSnapshot.newBuilder().apply { cards.forEach { addPending(it) } })
        .setServerTimeMs(serverTimeMs)
        .build()

/** 新挂出一张 */
fun pendingEvent(
    card: ApprovalRequest,
    serverTimeMs: Long = SERVER_NOW_MS,
): ApprovalEvent =
    ApprovalEvent.newBuilder().setPending(card).setServerTimeMs(serverTimeMs).build()

/** 一张结束了 */
fun resolvedEvent(
    id: String,
    text: String = "已在 Mac 上放行",
    outcome: ApprovalOutcome = ApprovalOutcome.APPROVAL_OUTCOME_ANSWERED,
    decision: ApprovalDecision = ApprovalDecision.APPROVAL_DECISION_ALLOW,
    serverTimeMs: Long = SERVER_NOW_MS,
): ApprovalEvent =
    ApprovalEvent
        .newBuilder()
        .setResolved(
            ApprovalResolved
                .newBuilder()
                .setRequestId(id)
                .setTaskId("task-$id")
                .setOutcome(outcome)
                .setDecision(decision)
                .setText(text),
        ).setServerTimeMs(serverTimeMs)
        .build()

/** 假 Mac 的「现在」:测试里当 Mac 时刻的零点 */
const val SERVER_NOW_MS = 1_734_400_000_000L
