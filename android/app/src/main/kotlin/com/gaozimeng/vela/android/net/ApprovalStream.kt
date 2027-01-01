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
import io.grpc.Status
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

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
 * 结局以流上的 resolved 为准;`FAILED_PRECONDITION`(always_not_offered)报回给界面提示;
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

        /** 超时重发也没成,或被拒:给用户一句提示,卡还在,可以再答 */
        Failed,
    }

    private val _state = MutableStateFlow(initialState)
    override val state: StateFlow<ApprovalState> = _state.asStateFlow()

    /** state 的改动(流上的归约、结局到点撤展示)都在这把锁里做,免得交错丢事件(流上的回调不在协程里) */
    private val stateLock = Any()

    private val calls =
        WatchCalls(
            scope = scope,
            link = link,
            tag = TAG,
            label = "放行流",
            firstEventTimeoutMs = firstEventTimeoutMs,
            reopenBackoffMs = reopenBackoffMs,
            maxReopenBackoffMs = maxReopenBackoffMs,
            callTimeoutMs = callTimeoutMs,
        )

    init {
        // 会话来了开流,会话没了收尾(这条流跟着前台服务自己的连接,不随界面进退)
        calls.watch(ApprovalServiceGrpc.getWatchMethod(), WatchApprovalsRequest.getDefaultInstance(), ::receive)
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

    /**
     * 答一次放行:一元调用,带截止时间快败;超时或 UNAVAILABLE 重发一次(契约说 Answer 可以重试)。
     * `ABORTED(approval_resolved)` 返回 [AnswerOutcome.Resolved]——不算失败,结局以流上的 resolved 为准;
     * `FAILED_PRECONDITION(always_not_offered)` 返回 [AnswerOutcome.NotOffered]。
     */
    override suspend fun answer(
        requestId: String,
        decision: ApprovalDecision,
    ): AnswerOutcome {
        val request =
            AnswerApprovalRequest
                .newBuilder()
                .setRequestId(requestId)
                .setDecision(decision)
                .build()
        val result = calls.unaryRetryingOnce(ApprovalServiceGrpc.getAnswerMethod(), request) ?: return AnswerOutcome.Failed
        val code = result.status.code
        val reason = errorReason(result.status, result.trailers)
        return when {
            result.status.isOk -> {
                Log.i(TAG, "回答已收下")
                AnswerOutcome.Delivered
            }

            code == Status.Code.ABORTED && reason == "approval_resolved" -> {
                Log.i(TAG, "这次放行已结束(别处先答了、超时或运行被停),结局以流为准")
                AnswerOutcome.Resolved
            }

            code == Status.Code.FAILED_PRECONDITION && reason == "always_not_offered" -> {
                Log.w(TAG, "这次没有可记的范围,「始终允许」给不了")
                AnswerOutcome.NotOffered
            }

            else -> {
                Log.w(TAG, "回答没成:$code")
                AnswerOutcome.Failed
            }
        }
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
