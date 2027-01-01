package com.gaozimeng.vela.android.questions

import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.gaozimeng.vela.android.net.QuestionStream
import com.gaozimeng.vela.android.proto.AnswerQuestionRequest
import com.gaozimeng.vela.android.proto.Question
import com.gaozimeng.vela.android.proto.QuestionSelection
import com.gaozimeng.vela.android.proto.QuestionSkip
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** 一条接进来的提问流:[QuestionStream] 实现,测试可换替身 */
interface QuestionAnswerer {
    val state: StateFlow<QuestionState>

    suspend fun answer(request: AnswerQuestionRequest): QuestionStream.AnswerOutcome
}

/** 一张卡上还没交的:跟着这张卡走,卡换了地方出(对话页、底部)、被放行盖住再回来都还在 */
@Stable
class QuestionDraft(
    val requestId: String,
) {
    /** 勾了的选项下标,按点的先后 */
    var picked by mutableStateOf(emptyList<Int>())

    /** 自己写的那一行 */
    val custom = TextFieldState()
}

/** 界面要看的一份 */
data class QuestionView(
    val state: QuestionState = QuestionState(),
    val draft: QuestionDraft? = null,
    /** 正在发,或 Mac 已经收下、等 resolved:按钮都点不了 */
    val sending: Boolean = false,
    /** 上一次没答上 */
    val failed: Boolean = false,
) {
    val isEmpty: Boolean get() = state.pending == null && state.ending == null
}

/** 卡上能做的三件事:回答只有这三个入口,别处打的、说的话都不算。都带着是哪张卡:点下去时已经换了一张的不算 */
interface QuestionActions {
    /** 点了一个选项:单选当场交,多选打勾或去掉 */
    fun pick(
        requestId: String,
        index: Int,
    )

    /** 交出勾了的与写了的;什么都没有不交 */
    fun submit(requestId: String)

    fun skip(requestId: String)
}

/** 进程级的提问中心:提问流只有一条(前台服务那条),界面从这里读、经这里回答(做法同放行中心) */
class QuestionCenter(
    private val scope: CoroutineScope,
) : QuestionActions {
    private val lock = Any()
    private var answerer: QuestionAnswerer? = null
    private var mirror: Job? = null
    private var draft: QuestionDraft? = null
    private var sendingId: String? = null
    private var failedId: String? = null

    private val _view = MutableStateFlow(QuestionView())
    val view: StateFlow<QuestionView> = _view.asStateFlow()

    fun attach(answerer: QuestionAnswerer) {
        synchronized(lock) {
            mirror?.cancel()
            this.answerer = answerer
            mirror = scope.launch { answerer.state.collect { receive(answerer, it) } }
        }
        receive(answerer, answerer.state.value)
    }

    /** 流撤了:回到空状态 */
    fun detach() {
        synchronized(lock) {
            mirror?.cancel()
            mirror = null
            answerer = null
            sendingId = null
            failedId = null
            publish(QuestionState())
        }
    }

    private fun receive(
        from: QuestionAnswerer,
        next: QuestionState,
    ) {
        synchronized(lock) {
            if (answerer === from) publish(next)
        }
    }

    /** 调用时拿着 [lock] */
    private fun publish(state: QuestionState = _view.value.state) {
        val id = state.pending?.requestId
        if (draft?.requestId != id) draft = id?.let(::QuestionDraft)
        _view.value =
            QuestionView(
                state = state,
                draft = draft,
                sending = id != null && sendingId == id,
                failed = id != null && failedId == id,
            )
    }

    /** 现在能答的那张:没有、不是点的那张、或正在发时是 null */
    private fun answerable(requestId: String): Question? {
        val now = _view.value
        return now.state.pending?.takeIf { it.requestId == requestId && !now.sending }
    }

    override fun pick(
        requestId: String,
        index: Int,
    ) {
        val card = answerable(requestId) ?: return
        if (index !in 0 until card.optionsCount) return
        if (!card.multiple) return send(card) { setSelection(QuestionSelection.newBuilder().addSelected(index)) }
        val current = draft?.takeIf { it.requestId == requestId } ?: return
        current.picked = if (index in current.picked) current.picked - index else current.picked + index
    }

    override fun submit(requestId: String) {
        val card = answerable(requestId) ?: return
        val current = draft?.takeIf { it.requestId == requestId } ?: return
        val written = current.custom.text.toString().trim()
        val picked = if (card.multiple) current.picked else emptyList()
        if (picked.isEmpty() && written.isEmpty()) return
        send(card) { setSelection(QuestionSelection.newBuilder().addAllSelected(picked).setCustom(written)) }
    }

    override fun skip(requestId: String) {
        val card = answerable(requestId) ?: return
        send(card) { setSkip(QuestionSkip.getDefaultInstance()) }
    }

    private fun send(
        card: Question,
        reply: AnswerQuestionRequest.Builder.() -> Unit,
    ) {
        val request = AnswerQuestionRequest.newBuilder().setRequestId(card.requestId).apply(reply).build()
        synchronized(lock) {
            val current = answerer ?: return
            if (sendingId == card.requestId) return
            sendingId = card.requestId
            failedId = null
            publish()
            scope.launch { settle(current, card.requestId, current.answer(request)) }
        }
    }

    /** 没答上的放开按钮;收下了或别处先答了的保持不可点,等流上的 resolved 撤卡 */
    private fun settle(
        from: QuestionAnswerer,
        requestId: String,
        outcome: QuestionStream.AnswerOutcome,
    ) {
        synchronized(lock) {
            if (answerer !== from || outcome != QuestionStream.AnswerOutcome.Failed) return
            if (sendingId == requestId) sendingId = null
            failedId = requestId
            publish()
        }
    }
}
