package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.approvals.ApprovalAnswerer
import com.gaozimeng.vela.android.approvals.ApprovalEnding
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.approvals.ENDING_DISPLAY_MS
import com.gaozimeng.vela.android.approvals.applyEvent
import com.gaozimeng.vela.android.approvals.expireEnding
import com.gaozimeng.vela.android.proto.AnswerApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalEvent
import com.gaozimeng.vela.android.proto.ApprovalServiceGrpc
import com.gaozimeng.vela.android.proto.WatchApprovalsRequest
import com.google.rpc.ErrorInfo
import io.grpc.CallOptions
import io.grpc.ClientCall
import io.grpc.Metadata
import io.grpc.MethodDescriptor
import io.grpc.Status
import io.grpc.protobuf.StatusProto
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.coroutineContext

/**
 * 放行流:在连接的会话([RemoteSession])上开一条 `ApprovalService.Watch`(ADR-0036 第 3.5、3.8 节)。
 *
 * 首条必为整份(snapshot),整份替换手里的;之后 pending 加卡、resolved 按 `request_id` 撤卡,
 * 每条都收进 [state](纯函数归约)。收尾的读法照 `common.proto` 的错误表:流以 UNAVAILABLE
 * (`stream_cancelled`)收尾后退避重开(节奏照 [ConversationStream]);重开后的 snapshot 整份替换
 * (手里不再挂着的卡据此撤掉);UNIMPLEMENTED(Mac 太旧)不重开;OK 当终态。每条事件带
 * `server_time_ms`,归约时记下与收到时刻的差,卡的剩余时间拿它校正。
 *
 * resolved 撤下的卡在 [state] 里停 [endingDisplayMs] 展示结局那句话,到点由这里撤掉展示。
 *
 * 回答([answer])是一元调用 `ApprovalService.Answer`,带截止时间快败;超时或 UNAVAILABLE 用
 * 同一个请求重发一次(契约说 Answer 可以重试)。`ABORTED(approval_resolved)` 不算失败——
 * 结局以流上的 resolved 为准;`FAILED_PRECONDITION`(always_not_offered、conversation_not_offered)报回给界面提示;
 * 其余错报失败。
 */
class ApprovalStream(
    private val scope: CoroutineScope,
    private val link: RemoteLink,
    /** 首条整份多久没等到就当这条流断了 */
    private val firstEventTimeoutMs: Long = FIRST_EVENT_TIMEOUT_MS,
    /** 断开之后第一次歇多久,之后翻倍 */
    private val reopenBackoffMs: Long = REOPEN_BACKOFF_MS,
    private val maxReopenBackoffMs: Long = MAX_REOPEN_BACKOFF_MS,
    /** 一元调用(回答)的截止时间 */
    private val callTimeoutMs: Long = CALL_TIMEOUT_MS,
    /** 结局那句话在卡上停多久 */
    private val endingDisplayMs: Long = ENDING_DISPLAY_MS,
    /** 本机时刻,收事件与展示结局都用它;测试换假钟 */
    private val now: () -> Long = System::currentTimeMillis,
    /** 起点的状态:测试与预览用,种子一份假的;正式跑从空开始 */
    initialState: ApprovalState = ApprovalState(),
) : ApprovalAnswerer {
    /** 一次回答的结局 */
    enum class AnswerOutcome {
        /** Mac 收下了;卡随后以流上的 resolved 撤下 */
        Delivered,

        /** `approval_resolved`:这次放行已结束(别处先答了、超时、运行被停)。不算失败,结局以流为准 */
        Resolved,

        /** `always_not_offered`:这次没有可记的范围;请求仍挂着,给用户一句提示 */
        NotOffered,

        /** `conversation_not_offered`:这张卡给不了「本次一直同意」;请求仍挂着 */
        ConversationNotOffered,

        /** 超时重发也没成,或被拒:给用户一句提示,卡还在,可以再答 */
        Failed,
    }

    /** 一条流收尾的读法 */
    private sealed interface StreamOutcome {
        /** 其余断开:退避重开;`gotFirst` 说这条流活过没有(活过的,退避从头算) */
        data class Dropped(val gotFirst: Boolean) : StreamOutcome

        /** UNIMPLEMENTED:Mac 太旧,不重开 */
        data object MacTooOld : StreamOutcome

        /** OK 收尾(契约说不会有)等终态:不再重开 */
        data object Terminal : StreamOutcome
    }

    private val _state = MutableStateFlow(initialState)
    override val state: StateFlow<ApprovalState> = _state.asStateFlow()

    /** state 的改动(流上的归约、结局到点撤展示)都在这把锁里做,免得交错丢事件(流上的回调不在协程里) */
    private val stateLock = Any()

    /** 现在开着的流 */
    @Volatile
    private var currentCall: ClientCall<*, *>? = null

    init {
        // 会话来了开流,会话没了收尾(这条流跟着前台服务自己的连接,不随界面进退)
        scope.launch { watchSession() }
    }

    private suspend fun watchSession() {
        coroutineScope {
            var current: Job? = null
            link.session.collect { session ->
                // 新的开之前先取消旧的
                current?.cancel()
                if (session == null) {
                    current = null
                } else {
                    current = launch { runSession(session) }
                }
            }
        }
    }

    /** 守一个会话:开流,断了退避重开,直到会话没了 */
    private suspend fun runSession(session: RemoteSession) {
        var backoff = reopenBackoffMs
        while (coroutineContext.isActive && link.session.value === session) {
            when (val outcome = openStream(session)) {
                is StreamOutcome.Dropped -> {
                    // 流活过又断的,退避从头算
                    if (outcome.gotFirst) backoff = reopenBackoffMs
                    Log.i(TAG, "放行流断了,$backoff 毫秒后重开")
                    delay(backoff)
                    backoff = (backoff * 2).coerceAtMost(maxReopenBackoffMs)
                }

                StreamOutcome.MacTooOld -> {
                    Log.w(TAG, "Mac 上的 Vela 太旧(放行服务没注册),不重开")
                    return
                }

                StreamOutcome.Terminal -> {
                    Log.w(TAG, "放行流以 OK 收尾(契约说不该有),不再重开")
                    return
                }
            }
        }
    }

    /**
     * 开一条流,挂起等它收尾。协程只在 `onClose` 一处恢复(消息到了之后流再断的窄窗口里,
     * 收两次会抛异常,照对话流的做法)。
     */
    private suspend fun openStream(session: RemoteSession): StreamOutcome {
        val call = session.newCall(ApprovalServiceGrpc.getWatchMethod())
        currentCall = call
        val gotFirst = AtomicBoolean(false)
        val startedAtNanos = System.nanoTime()
        Log.i(TAG, "开放行流")
        // 首个事件的闸门:到点没等到就取消,按断开处理
        val gate =
            scope.launch {
                delay(firstEventTimeoutMs)
                if (!gotFirst.get()) {
                    Log.w(TAG, "$firstEventTimeoutMs 毫秒没等到首个事件,取消这条流")
                    call.cancel("首个事件超时", null)
                }
            }
        try {
            return suspendCancellableCoroutine { cont ->
                call.start(
                    object : ClientCall.Listener<ApprovalEvent>() {
                        override fun onMessage(message: ApprovalEvent) {
                            if (gotFirst.compareAndSet(false, true)) {
                                Log.i(TAG, "首条事件到达,距开流 ${(System.nanoTime() - startedAtNanos) / 1_000_000} 毫秒")
                            }
                            receive(message)
                            // 底层接口要自己要消息:不 request 的话只送来第一条
                            call.request(1)
                        }

                        override fun onClose(status: Status, trailers: Metadata) {
                            Log.i(TAG, "放行流收尾:${status.code}${status.description.orEmpty().ifBlank { "" }}")
                            cont.resume(outcomeFrom(status, gotFirst.get())) {}
                        }
                    },
                    session.metadata(),
                )
                call.request(1)
                call.sendMessage(WatchApprovalsRequest.getDefaultInstance())
                call.halfClose()
                cont.invokeOnCancellation { call.cancel("会话已换", null) }
            }
        } finally {
            gate.cancel()
            if (currentCall === call) currentCall = null
        }
    }

    /** 流上的一条事件收进状态;新撤下的结局排一个到点撤展示的 */
    private fun receive(event: ApprovalEvent) {
        val newEnding: ApprovalEnding?
        synchronized(stateLock) {
            val before = _state.value
            val after = before.applyEvent(event, now())
            _state.value = after
            newEnding = after.endings.lastOrNull()?.takeIf { after.endings.size > before.endings.size }
        }
        if (newEnding != null) {
            scope.launch {
                delay(endingDisplayMs)
                synchronized(stateLock) { _state.value = _state.value.expireEnding(newEnding) }
            }
        }
    }

    private fun outcomeFrom(
        status: Status,
        gotFirst: Boolean,
    ): StreamOutcome =
        when (status.code) {
            // 契约:流不以 OK 收尾,客户端把 OK 当终态
            Status.Code.OK -> StreamOutcome.Terminal

            Status.Code.UNIMPLEMENTED -> StreamOutcome.MacTooOld

            // UNAVAILABLE(stream_cancelled:断开、停机)与其余断开都退避重开;自己取消的(闸门、会话换了)
            // 按没等到首条算断开,活过的话退避从头算(会话换了的话外层循环自己会退出)
            else -> StreamOutcome.Dropped(gotFirst)
        }

    /**
     * 答一次放行:一元调用,带截止时间快败;超时或 UNAVAILABLE 重发一次(契约说 Answer 可以重试)。
     * `ABORTED(approval_resolved)` 返回 [AnswerOutcome.Resolved]——不算失败,结局以流上的 resolved 为准;
     * `FAILED_PRECONDITION(always_not_offered)` 返回 [AnswerOutcome.NotOffered],
     * `conversation_not_offered` 返回 [AnswerOutcome.ConversationNotOffered]。
     */
    override suspend fun answer(
        requestId: String,
        decision: ApprovalDecision,
    ): AnswerOutcome {
        val session = link.session.value ?: return AnswerOutcome.Failed
        val request =
            AnswerApprovalRequest
                .newBuilder()
                .setRequestId(requestId)
                .setDecision(decision)
                .build()
        repeat(2) {
            val result = unaryCall(session, ApprovalServiceGrpc.getAnswerMethod(), request)
            when {
                result.status.isOk -> {
                    Log.i(TAG, "回答已收下")
                    return AnswerOutcome.Delivered
                }

                result.status.code == Status.Code.ABORTED &&
                    reasonFrom(result.status, result.trailers) == "approval_resolved" -> {
                    Log.i(TAG, "这次放行已结束(别处先答了、超时或运行被停),结局以流为准")
                    return AnswerOutcome.Resolved
                }

                result.status.code == Status.Code.FAILED_PRECONDITION &&
                    reasonFrom(result.status, result.trailers) == "always_not_offered" -> {
                    Log.w(TAG, "这次没有可记的范围,「始终允许」给不了")
                    return AnswerOutcome.NotOffered
                }

                result.status.code == Status.Code.FAILED_PRECONDITION &&
                    reasonFrom(result.status, result.trailers) == "conversation_not_offered" -> {
                    Log.w(TAG, "这张卡给不了「本次一直同意」")
                    return AnswerOutcome.ConversationNotOffered
                }

                // 超时或 UNAVAILABLE:重发一次;其余错不重试
                result.status.code == Status.Code.DEADLINE_EXCEEDED || result.status.code == Status.Code.UNAVAILABLE -> Unit

                else -> {
                    Log.w(TAG, "回答被拒:${result.status.code}")
                    return AnswerOutcome.Failed
                }
            }
        }
        Log.w(TAG, "回答没送到(重试过一次)")
        return AnswerOutcome.Failed
    }

    /** 一元调用:带截止时间快败;只在 `onClose` 一处恢复(回包先存着) */
    private class UnaryResult<RespT>(
        val status: Status,
        val trailers: Metadata?,
        val message: RespT?,
    )

    private suspend fun <ReqT, RespT> unaryCall(
        session: RemoteSession,
        method: MethodDescriptor<ReqT, RespT>,
        request: ReqT,
    ): UnaryResult<RespT> =
        suspendCancellableCoroutine { cont ->
            val call =
                session.newCall(method, CallOptions.DEFAULT.withDeadlineAfter(callTimeoutMs, TimeUnit.MILLISECONDS))
            call.start(
                object : ClientCall.Listener<RespT>() {
                    private var message: RespT? = null

                    override fun onMessage(message: RespT) {
                        this.message = message
                    }

                    override fun onClose(status: Status, trailers: Metadata) {
                        // 只在流收尾时恢复,回包先存着:消息到了之后流再断不会恢复两次
                        cont.resume(UnaryResult(status, trailers, message)) {}
                    }
                },
                session.metadata(),
            )
            call.request(1)
            call.sendMessage(request)
            call.halfClose()
            cont.invokeOnCancellation { call.cancel("已取消", null) }
        }

    /**
     * 错误原因:先读 `grpc-status-details-bin` 里的 `google.rpc.ErrorInfo.reason`,
     * 读不到再认 status message 的前缀(冒号前)。`common.proto` 的错误表。
     */
    private fun reasonFrom(
        status: Status,
        trailers: Metadata?,
    ): String {
        if (trailers != null) {
            val rpc =
                try {
                    StatusProto.fromStatusAndTrailers(status, trailers)
                } catch (e: Exception) {
                    null
                }
            val info = rpc?.detailsList?.filterIsInstance<ErrorInfo>()?.firstOrNull()
            if (info != null) return info.reason
        }
        return status.description?.substringBefore(':')?.trim().orEmpty()
    }

    private companion object {
        /** 流式调用不设截止时间,自己加「首个事件 15 秒」闸门(common.proto 文件头) */
        const val FIRST_EVENT_TIMEOUT_MS = 15_000L

        /** 断开之后第一次歇多久,之后翻倍封顶(与对话流同节奏) */
        const val REOPEN_BACKOFF_MS = 1_000L

        const val MAX_REOPEN_BACKOFF_MS = 15_000L

        /** 一元调用的截止时间(与对话流的一元调用同量级) */
        const val CALL_TIMEOUT_MS = 8_000L

        /** 诊断日志的 tag */
        const val TAG = "VelaApproval"
    }
}
