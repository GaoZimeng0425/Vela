package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.proto.ApprovalDecision
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** 回答之后给用户看的一句提示(空与错:说出了什么) */
enum class ApprovalNotice {
    /** `always_not_offered`:这次说不清范围,「始终允许」给不了;请求还挂着,可以再答 */
    AlwaysNotOffered,

    /** 超时重发也没答上:卡还在,可以再答 */
    AnswerFailed,
}

/**
 * 一条接进来的放行流:[ApprovalStream] 实现,测试换替身。
 * 状态从它镜像,回答经它送出——界面与流之间只有这一个面。
 */
interface ApprovalAnswerer {
    /** 流上归约出的放行状态(整份) */
    val state: StateFlow<ApprovalState>

    suspend fun answer(
        requestId: String,
        decision: ApprovalDecision,
    ): ApprovalStream.AnswerOutcome
}

/**
 * 进程级的放行中心:放行流只有一条(前台服务那条),前台界面从这里读同一份状态、经同一个入口回答
 * (ADR-0036 第 3.8 节;回前台不重开放行流)。[VelaApplication] 持有一份;
 * 前台服务起自己的连接与 [ApprovalStream] 后 [attach] 进来,停了再 [detach]。
 *
 * 回答的错只在这里翻成给用户看的一句:[ApprovalNotice];结局一律以流上的 resolved 为准
 * (`approval_resolved` 不算失败,由流自己把卡撤成结局)。
 */
class ApprovalCenter(
    private val scope: CoroutineScope,
) {
    private val lock = Any()

    /** 现在接进来的流;界面读的 [state] 镜像它的状态 */
    @Volatile
    private var answerer: ApprovalAnswerer? = null

    private var mirror: Job? = null

    private val _state = MutableStateFlow(ApprovalState())
    val state: StateFlow<ApprovalState> = _state.asStateFlow()

    private val _answering = MutableStateFlow<Set<String>>(emptySet())
    val answering: StateFlow<Set<String>> = _answering.asStateFlow()

    private val _notice = MutableStateFlow<ApprovalNotice?>(null)
    val notice: StateFlow<ApprovalNotice?> = _notice.asStateFlow()

    /** 服务把它的流接进来:界面从这一刻起读到真状态 */
    fun attach(answerer: ApprovalAnswerer) {
        synchronized(lock) {
            mirror?.cancel()
            this.answerer = answerer
            mirror =
                scope.launch {
                    answerer.state.collect { _state.value = it }
                }
        }
        // 收集起跑前先对齐一次,界面第一帧就有真状态
        _state.value = answerer.state.value
    }

    /** 流撤了(解除配对、服务停了):回到空状态,没答上的那句也收掉,不留到下次配对 */
    fun detach() {
        synchronized(lock) {
            mirror?.cancel()
            mirror = null
            answerer = null
            _notice.value = null
        }
        _state.value = ApprovalState()
    }

    /**
     * 答一张卡。同一张卡一次只有一个答在途(按钮全灭的依据就是 [answering]);
     * 「始终允许」给不了或没答上,给一句提示;其余结局以流上的 resolved 为准,这里不说话。
     */
    fun answer(
        requestId: String,
        decision: ApprovalDecision,
    ) {
        val current = synchronized(lock) { answerer } ?: return
        _notice.value = null
        if (requestId in _answering.value) return
        _answering.value = _answering.value + requestId
        scope.launch {
            try {
                when (current.answer(requestId, decision)) {
                    ApprovalStream.AnswerOutcome.NotOffered -> say(ApprovalNotice.AlwaysNotOffered, from = current)

                    ApprovalStream.AnswerOutcome.Failed -> say(ApprovalNotice.AnswerFailed, from = current)

                    ApprovalStream.AnswerOutcome.Delivered, ApprovalStream.AnswerOutcome.Resolved -> Unit
                }
            } finally {
                _answering.value = _answering.value - requestId
            }
        }
    }

    /** 给一句提示;答的那条流([from])已经撤了就不说,晚到的不算数 */
    private fun say(
        notice: ApprovalNotice,
        from: ApprovalAnswerer,
    ) {
        synchronized(lock) {
            if (answerer === from) _notice.value = notice
        }
    }

    /** 点了提示那句:收掉 */
    fun dismissNotice() {
        _notice.value = null
    }
}
