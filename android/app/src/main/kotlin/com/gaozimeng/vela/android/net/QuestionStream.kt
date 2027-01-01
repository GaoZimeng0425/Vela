package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.approvals.ENDING_DISPLAY_MS
import com.gaozimeng.vela.android.proto.AnswerQuestionRequest
import com.gaozimeng.vela.android.proto.QuestionEvent
import com.gaozimeng.vela.android.proto.QuestionServiceGrpc
import com.gaozimeng.vela.android.proto.WatchQuestionsRequest
import com.gaozimeng.vela.android.questions.QuestionAnswerer
import com.gaozimeng.vela.android.questions.QuestionState
import com.gaozimeng.vela.android.questions.applyEvent
import com.gaozimeng.vela.android.questions.expireEnding
import io.grpc.Status
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.getAndUpdate
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * 提问流(ADR-0070 第 9 条):同一条连接上的 `QuestionService.Watch`,开流、重开与回答的做法同 [ApprovalStream]
 * (共用 [WatchCalls])。旧的 Mac 没有这个服务(UNIMPLEMENTED):不重开,状态一直是空的。
 */
class QuestionStream(
    private val scope: CoroutineScope,
    link: RemoteLink,
    firstEventTimeoutMs: Long = 15_000L,
    reopenBackoffMs: Long = 1_000L,
    maxReopenBackoffMs: Long = 15_000L,
    callTimeoutMs: Long = 8_000L,
    /** 结局那句话在卡上停多久 */
    private val endingDisplayMs: Long = ENDING_DISPLAY_MS,
    private val now: () -> Long = System::currentTimeMillis,
) : QuestionAnswerer {
    /** 一次回答的结局 */
    enum class AnswerOutcome {
        /** Mac 收下了;卡随后以流上的 resolved 撤下 */
        Delivered,

        /** `question_resolved`:别处先答了、跳过了或到点了。不算失败,结局以流为准 */
        Resolved,

        /** 超时重发也没成,或被拒:卡还在,可以再答 */
        Failed,
    }

    private val _state = MutableStateFlow(QuestionState())
    override val state: StateFlow<QuestionState> = _state.asStateFlow()

    private val calls =
        WatchCalls(scope, link, TAG, "提问流", firstEventTimeoutMs, reopenBackoffMs, maxReopenBackoffMs, callTimeoutMs)

    init {
        calls.watch(QuestionServiceGrpc.getWatchMethod(), WatchQuestionsRequest.getDefaultInstance(), ::receive)
    }

    /** 流上的一条事件收进状态;新撤下的结局排一个到点撤展示的 */
    private fun receive(event: QuestionEvent) {
        val receivedAt = now()
        val before = _state.getAndUpdate { it.applyEvent(event, receivedAt) }
        val ending = before.applyEvent(event, receivedAt).ending
        if (ending != null && ending != before.ending) {
            scope.launch {
                delay(endingDisplayMs)
                _state.update { it.expireEnding(ending) }
            }
        }
    }

    override suspend fun answer(request: AnswerQuestionRequest): AnswerOutcome {
        val result = calls.unaryRetryingOnce(QuestionServiceGrpc.getAnswerMethod(), request) ?: return AnswerOutcome.Failed
        return when {
            result.status.isOk -> AnswerOutcome.Delivered

            result.status.code == Status.Code.ABORTED && errorReason(result.status, result.trailers) == "question_resolved" ->
                AnswerOutcome.Resolved

            else -> {
                Log.w(TAG, "回答没成:${result.status.code}")
                AnswerOutcome.Failed
            }
        }
    }

    private companion object {
        const val TAG = "VelaQuestion"
    }
}
