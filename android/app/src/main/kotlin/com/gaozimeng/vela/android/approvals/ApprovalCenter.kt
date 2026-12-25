package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.ConcurrentHashMap

/** 回答之后给用户看的一句提示(空与错:说出了什么) */
enum class ApprovalNotice {
    /** `always_not_offered`:这次说不清范围,「始终允许」给不了;请求还挂着,可以再答 */
    AlwaysNotOffered,

    /** `conversation_not_offered`:这张卡给不了「本次一直同意」;请求还挂着,可以再答 */
    ConversationNotOffered,

    /** 超时重发也没答上:卡还在,可以再答 */
    AnswerFailed,

    /** 还能撤回的那几秒里卡没了(别处先答、超时、任务停了),没有发出 */
    Ended,

    /** 到发出的那一刻已经过了时限,没有发出 */
    Expired,

    /** 到发出的那一刻卡上的内容变了,没有发出 */
    Changed,
}

/** 放行点下去之后,这么久之内能撤回 */
const val APPROVAL_UNDO_MS = 3_000L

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
 * [state] 是流上的原样(通知跟着它走);[visible] 是给界面看的:点了放行、还在撤回时限里的卡从
 * [ApprovalState.pending] 挪到 [ApprovalState.held]。拒绝以外的回答晚 [holdMs] 才真的发([undo] 撤回,
 * [flush] 立刻发),拒绝立刻发。扣着的只在内存里:进程被杀等于没放行。
 *
 * 一张卡只发一次;手里没有这张卡的编号一律不发。回答的错只在这里翻成给用户看的一句:[ApprovalNotice];
 * 结局一律以流上的 resolved 为准。
 */
class ApprovalCenter(
    private val scope: CoroutineScope,
    private val holdMs: Long = APPROVAL_UNDO_MS,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private class Held(
        val hold: ApprovalHold,
        val timer: Job?,
    )

    private val lock = Any()

    /** 现在接进来的流 */
    private var answerer: ApprovalAnswerer? = null

    private var mirror: Job? = null

    /** 扣着与正在发的放行,按点下去的先后 */
    private val holds = LinkedHashMap<String, Held>()

    /** Mac 已经收下回答(或说已经结束)的编号:不再发第二次 */
    private val delivered = HashSet<String>()

    private val _state = MutableStateFlow(ApprovalState())
    val state: StateFlow<ApprovalState> = _state.asStateFlow()

    private val _visible = MutableStateFlow(ApprovalState())
    val visible: StateFlow<ApprovalState> = _visible.asStateFlow()

    private val _committed = MutableStateFlow<Set<String>>(emptySet())

    /** 用户在 App 里已经点过、不必再弹通知的编号 */
    val committed: StateFlow<Set<String>> = _committed.asStateFlow()

    private val _undelivered = MutableStateFlow<Set<String>>(emptySet())

    /** 发过、没送到的编号:再弹通知时要写明 */
    val undelivered: StateFlow<Set<String>> = _undelivered.asStateFlow()

    private val _answering = MutableStateFlow<Set<String>>(emptySet())
    val answering: StateFlow<Set<String>> = _answering.asStateFlow()

    private val _notice = MutableStateFlow<ApprovalNotice?>(null)
    val notice: StateFlow<ApprovalNotice?> = _notice.asStateFlow()

    /** 每张卡点过几下(通知与 App 里的都算):还没发出去的那一下,只要后面又点过就作废 */
    private val taps = ConcurrentHashMap<String, Int>()

    /** 点了一下,返回这一下的编号 */
    fun tapped(requestId: String): Int = taps.merge(requestId, 1, Int::plus)!!

    fun isLatestTap(
        requestId: String,
        ticket: Int,
    ): Boolean = taps[requestId] == ticket

    /** 服务把它的流接进来:界面从这一刻起读到真状态 */
    fun attach(answerer: ApprovalAnswerer) {
        synchronized(lock) {
            mirror?.cancel()
            this.answerer = answerer
            mirror = scope.launch { answerer.state.collect { receive(answerer, it) } }
        }
        // 收集起跑前先对齐一次,界面第一帧就有真状态
        receive(answerer, answerer.state.value)
    }

    /** 流撤了(解除配对、断开、服务停了):回到空状态,扣着的丢掉不发 */
    fun detach() {
        synchronized(lock) {
            mirror?.cancel()
            mirror = null
            answerer = null
            holds.values.forEach { it.timer?.cancel() }
            holds.clear()
            delivered.clear()
            _undelivered.value = emptySet()
            _notice.value = null
            _state.value = ApprovalState()
            publish()
        }
    }

    /** 流上来了一份新状态:扣着的卡不在了就作废,不发 */
    private fun receive(
        from: ApprovalAnswerer,
        next: ApprovalState,
    ) {
        synchronized(lock) {
            if (answerer !== from) return
            _state.value = next
            val waiting = next.pending.mapTo(HashSet()) { it.requestId }
            val ended = next.endings.mapTo(HashSet()) { it.resolved.requestId }
            holds.keys.filter { it !in waiting }.forEach { id ->
                val gone = holds.remove(id) ?: return@forEach
                gone.timer?.cancel()
                // 有结局那句的,卡上自己会说
                if (!gone.hold.sending && id !in ended) _notice.value = ApprovalNotice.Ended
            }
            publish()
        }
    }

    /** 调用时拿着 [lock] */
    private fun publish() {
        val raw = _state.value
        _visible.value =
            raw.copy(
                pending = raw.pending.filterNot { it.requestId in holds },
                held = holds.values.map { it.hold },
            )
        _committed.value = holds.keys + delivered
    }

    /** 界面上答一张卡:拒绝立刻发;其余几种先扣下 [holdMs] */
    fun answer(
        requestId: String,
        decision: ApprovalDecision,
    ) {
        tapped(requestId)
        synchronized(lock) {
            _notice.value = null
            val card = sendable(requestId) ?: return
            if (decision == ApprovalDecision.APPROVAL_DECISION_DENY || holdMs <= 0) {
                val current = claim(requestId) ?: return
                scope.launch { send(current, requestId, decision) }
                return
            }
            val timer =
                scope.launch {
                    delay(holdMs)
                    release(requestId)
                }
            holds[requestId] = Held(ApprovalHold(card, decision, sending = false, undo = { undo(requestId) }), timer)
            publish()
        }
    }

    /** 撤回:还没发的放行作废,卡放回来 */
    fun undo(requestId: String) {
        synchronized(lock) {
            val held = holds[requestId]?.takeUnless { it.hold.sending } ?: return
            held.timer?.cancel()
            holds.remove(requestId)
            publish()
        }
    }

    /** App 要退到后台了:扣着的立刻发 */
    fun flush() {
        val waiting = synchronized(lock) { holds.filterValues { !it.hold.sending }.keys.toList() }
        waiting.forEach(::release)
    }

    /** 时限到了:再核对一遍这张卡还在等、内容没变、没过期,才发 */
    private fun release(requestId: String) {
        synchronized(lock) {
            val held = holds[requestId]?.takeUnless { it.hold.sending } ?: return
            val card = _state.value.pending.firstOrNull { it.requestId == requestId } ?: return
            val refusal =
                when {
                    card != held.hold.card -> ApprovalNotice.Changed
                    expired(card) -> ApprovalNotice.Expired
                    else -> null
                }
            if (refusal != null) {
                holds.remove(requestId)
                _notice.value = refusal
                publish()
                held.timer?.cancel()
                return
            }
            val current = claim(requestId) ?: return
            holds[requestId] = Held(held.hold.copy(sending = true), timer = null)
            publish()
            scope.launch { send(current, requestId, held.hold.decision) }
            held.timer?.cancel()
        }
    }

    /** 过了时限没有(按最近一条事件校正过的 Mac 时刻) */
    fun expired(card: ApprovalRequest): Boolean = card.deadlineMs > 0 && card.deadlineMs <= now() - _state.value.serverOffsetMs

    /** 这张卡还在等、也没在答:调用时拿着 [lock] */
    private fun sendable(requestId: String): ApprovalRequest? {
        if (requestId in holds || requestId in delivered || requestId in _answering.value) return null
        return _state.value.pending.firstOrNull { it.requestId == requestId }
    }

    /** 占住这个编号,返回要经哪条流发;调用时拿着 [lock] */
    private fun claim(requestId: String): ApprovalAnswerer? {
        val current = answerer ?: return null
        if (requestId in _answering.value) return null
        _answering.update { it + requestId }
        _undelivered.value = _undelivered.value - requestId
        return current
    }

    /** 通知上答的:不扣,立刻发。null = 没发(没有这张卡、已经在答或答过) */
    suspend fun sendNow(
        requestId: String,
        decision: ApprovalDecision,
    ): ApprovalStream.AnswerOutcome? {
        val current =
            synchronized(lock) {
                sendable(requestId) ?: return null
                claim(requestId) ?: return null
            }
        return send(current, requestId, decision)
    }

    /** 等这张卡出现(进程刚起、流还没接上时);到点还没有就是 null */
    suspend fun awaitCard(
        requestId: String,
        timeoutMs: Long,
    ): ApprovalRequest? {
        fun ApprovalState.find() = pending.firstOrNull { it.requestId == requestId }
        return state.value.find() ?: withTimeoutOrNull(timeoutMs) { state.first { it.find() != null }.find() }
    }

    private suspend fun send(
        current: ApprovalAnswerer,
        requestId: String,
        decision: ApprovalDecision,
    ): ApprovalStream.AnswerOutcome {
        try {
            val outcome = current.answer(requestId, decision)
            settle(current, requestId, outcome)
            return outcome
        } finally {
            _answering.update { it - requestId }
        }
    }

    /** 记下结局;答的那条流已经撤了就不算数 */
    private fun settle(
        from: ApprovalAnswerer,
        requestId: String,
        outcome: ApprovalStream.AnswerOutcome,
    ) {
        synchronized(lock) {
            if (answerer !== from) return
            when (outcome) {
                ApprovalStream.AnswerOutcome.Delivered, ApprovalStream.AnswerOutcome.Resolved -> delivered += requestId

                ApprovalStream.AnswerOutcome.NotOffered -> {
                    holds.remove(requestId)
                    _notice.value = ApprovalNotice.AlwaysNotOffered
                }

                ApprovalStream.AnswerOutcome.ConversationNotOffered -> {
                    holds.remove(requestId)
                    _notice.value = ApprovalNotice.ConversationNotOffered
                }

                ApprovalStream.AnswerOutcome.Failed -> {
                    _undelivered.value = _undelivered.value + requestId
                    holds.remove(requestId)
                    _notice.value = ApprovalNotice.AnswerFailed
                }
            }
            publish()
        }
    }

    /** 点了提示那句:收掉 */
    fun dismissNotice() {
        _notice.value = null
    }
}
