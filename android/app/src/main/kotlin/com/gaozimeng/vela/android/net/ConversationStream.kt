package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.applyHistory
import com.gaozimeng.vela.android.chat.reduce
import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.ConversationServiceGrpc
import com.gaozimeng.vela.android.proto.HistoryRequest
import com.gaozimeng.vela.android.proto.OpenConversationRequest
import com.gaozimeng.vela.android.proto.SendRequest
import com.gaozimeng.vela.android.proto.StopRequest
import com.google.rpc.ErrorInfo
import io.grpc.CallOptions
import io.grpc.ClientCall
import io.grpc.Metadata
import io.grpc.MethodDescriptor
import io.grpc.Status
import io.grpc.protobuf.StatusProto
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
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
 * 对话流:在连接的会话([RemoteSession],同一条通道与令牌)上开一条服务端流。
 *
 * 首条必为整份([ConversationEvent] 的 snapshot),之后增量按产出先后到达,
 * 每条都收进 [chat](纯函数归约)。流式调用不设截止时间,自己加「首个事件 [firstEventTimeoutMs]」闸门,
 * 到点没等到就取消并按断开处理。收尾的读法照 `common.proto` 的错误表:
 * UNAVAILABLE(`conversation_switched`)立即重开;其余断开按退避重开(重开 = 重新拿首条整份);
 * UNIMPLEMENTED(Mac 上的 Vela 太旧)不重开,报给界面;OK 当终态,不再重开。
 * 任意时刻只开一条流:会话换了先取消旧的;会话没了([RemoteLink.session] 回 null)流收尾。
 *
 * 翻页([loadOlder])、发话([send])、停止([stop])三个一元调用共用这条会话,设截止时间快败;
 * 发话超时或收不下时用同一个 client_request_id 重发一次(服务端按编号去重),停止可重试一次。
 */
class ConversationStream(
    private val scope: CoroutineScope,
    private val link: RemoteLink,
    /** 首条整份至少带最后几行 */
    private val limit: Int = DEFAULT_LIMIT,
    /** 多久没等到首个事件就当这条流断了 */
    private val firstEventTimeoutMs: Long = FIRST_EVENT_TIMEOUT_MS,
    /** 断开之后第一次歇多久,之后翻倍 */
    private val reopenBackoffMs: Long = REOPEN_BACKOFF_MS,
    private val maxReopenBackoffMs: Long = MAX_REOPEN_BACKOFF_MS,
    /** 一元调用(翻页、发话、停止)的截止时间 */
    private val callTimeoutMs: Long = CALL_TIMEOUT_MS,
    /** 起点的状态:测试与截图预览用,种子一份假的列表;正式跑从空开始 */
    initialState: ConversationState = ConversationState(),
) {
    /** 对话流此刻的健康度,给界面(顶栏)用 */
    enum class Health {
        /** 没有会话(退到后台、没配对、还没连上) */
        Offline,

        /** 流开着或正在重开 */
        Live,

        /** 流断在半路,退避之后重开 */
        Reconnecting,

        /** Mac 上的 Vela 太旧,对话服务整个没注册;不重开 */
        MacTooOld,
    }

    /** 一次发话的结局 */
    sealed interface SendOutcome {
        /** 入口收下了;那句话随后以行的插入从流上来 */
        data object Delivered : SendOutcome

        /** 服务端拒了(`bad_request`):空话或编号对不上,没有执行。原因是 Mac 给的那句 */
        data class Rejected(val reason: String) : SendOutcome

        /** 没连着,或者 Mac 在门口就挡下了:肯定没有执行 */
        data object NotSent : SendOutcome

        /** 带的附件编号里有用不了的([ids];空 = 没说是哪几个),整句没有执行 */
        data class AttachmentsGone(val ids: Set<String>) : SendOutcome

        /** 发了没等到回执(超时重发一次也没成):送没送到说不准 */
        data object Failed : SendOutcome
    }

    /** 对话已经接上的那台 Mac:配对令牌,与 Vela 这次启动的编号(它一重启,发话的去重记录就没了) */
    data class LiveMac(
        val token: String,
        val bootId: String,
    )

    /** 一条流收尾的读法 */
    private sealed interface StreamOutcome {
        /** `conversation_switched`:立即重开 */
        data object Switched : StreamOutcome

        /** 其余断开:退避重开;`gotFirst` 说这条流活过没有(活过的,退避从头算) */
        data class Dropped(val gotFirst: Boolean) : StreamOutcome

        /** UNIMPLEMENTED:Mac 太旧,不重开 */
        data object MacTooOld : StreamOutcome

        /** OK 收尾(契约说不会有)等终态:不再重开 */
        data object Terminal : StreamOutcome
    }

    private val _chat = MutableStateFlow(initialState)
    val chat: StateFlow<ConversationState> = _chat.asStateFlow()

    private val _health = MutableStateFlow(Health.Offline)
    val health: StateFlow<Health> = _health.asStateFlow()

    /** chat 的改动(流上的归约、翻页的插入)都在这把锁里做,免得两处交错丢事件(流上的回调不在协程里) */
    private val chatLock = Any()

    /** 现在开着的流;翻页游标过期时取消它好立刻重开 */
    @Volatile
    private var currentCall: ClientCall<*, *>? = null

    /** 手里这份是哪台 Mac 的(配对令牌);改动与 [chat] 同一把锁 */
    private var owner: String? = null

    /** 手里这份是连着时收到的,不是上次存的;与 [chat] 同一把锁 */
    private var fresh = false

    /** 首条整份已经到了的那个会话:没到之前手里是上次存的,拿它的行号去翻页对不上 */
    @Volatile
    private var liveSession: RemoteSession? = null

    private val _live = MutableStateFlow<LiveMac?>(null)

    /** 首条整份已经到了的那台 Mac;没连上、流断着都是 null。翻页与发话的排队看它 */
    val live: StateFlow<LiveMac?> = _live.asStateFlow()

    /** 翻页一次只翻一页 */
    private val historyInFlight = AtomicBoolean(false)

    init {
        // 会话来了开流,会话没了收尾(前后台的规矩由连接管:回到前台才连、退到后台就断)
        scope.launch { watch() }
    }

    /** 手里的不是 [token] 这台 Mac 的就清掉(换了一台、解除了配对) */
    fun forgetOthers(token: String?) {
        synchronized(chatLock) {
            if (token != null && owner == token) return
            owner = null
            fresh = false
            _chat.value = ConversationState()
        }
    }

    /** 先摆上 [token] 这台 Mac 上次存的那份;它已经给了新的就不动,别拿旧的盖新的 */
    fun stage(
        token: String,
        saved: ConversationState?,
    ) {
        synchronized(chatLock) {
            if (owner == token && fresh) return
            owner = token
            fresh = false
            if (saved != null) _chat.value = saved
        }
    }

    /** 手里这份,是连着 [token] 这台 Mac 时收到的才给(存盘用) */
    fun contentOf(token: String): ConversationState? = synchronized(chatLock) { _chat.value.takeIf { fresh && owner == token } }

    private suspend fun watch() {
        coroutineScope {
            var current: Job? = null
            link.session.collect { session ->
                // 新的开之前先取消旧的,并等它真的停下再动状态:取消是合作的,它可能正要把自己那一档状态写回去,
                // 不等的话会话没了之后 Offline 会被盖成 Reconnecting,界面一直显示在重连
                current?.cancelAndJoin()
                if (session == null) {
                    _health.value = Health.Offline
                    current = null
                } else {
                    current = launch { runSession(session) }
                }
            }
        }
    }

    /** 守一个会话:开流,断了按原因重开,直到会话没了 */
    private suspend fun runSession(session: RemoteSession) {
        var backoff = reopenBackoffMs
        while (coroutineContext.isActive && link.session.value === session) {
            if (link.session.value === session) _health.value = Health.Reconnecting
            when (val outcome = openStream(session)) {
                StreamOutcome.Switched -> Log.i(TAG, "换了一场对话,立即重开") // 立即重开,间隔不涨

                is StreamOutcome.Dropped -> {
                    // 流活过又断的,退避从头算
                    if (outcome.gotFirst) backoff = reopenBackoffMs
                    if (link.session.value === session) _health.value = Health.Reconnecting
                    Log.i(TAG, "对话流断了,$backoff 毫秒后重开")
                    delay(backoff)
                    backoff = (backoff * 2).coerceAtMost(maxReopenBackoffMs)
                }

                StreamOutcome.MacTooOld -> {
                    Log.w(TAG, "Mac 上的 Vela 太旧(对话服务没注册),不重开")
                    if (link.session.value === session) _health.value = Health.MacTooOld
                    return
                }

                StreamOutcome.Terminal -> {
                    Log.w(TAG, "对话流以 OK 收尾(契约说不该有),不再重开")
                    return
                }
            }
        }
    }

    /**
     * 开一条流,挂起等它收尾。协程只在 `onClose` 一处恢复:消息到了之后流再断的窄窗口里,
     * 收两次会抛异常(第 3 步评审抓过的坑)。
     */
    private suspend fun openStream(session: RemoteSession): StreamOutcome {
        val call = session.newCall(ConversationServiceGrpc.getOpenMethod())
        currentCall = call
        val gotFirst = AtomicBoolean(false)
        val startedAtNanos = System.nanoTime()
        Log.i(TAG, "开对话流")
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
                    object : ClientCall.Listener<ConversationEvent>() {
                        override fun onMessage(message: ConversationEvent) {
                            receive(session, message)
                            if (gotFirst.compareAndSet(false, true)) {
                                Log.i(TAG, "首条事件到达,距开流 ${(System.nanoTime() - startedAtNanos) / 1_000_000} 毫秒")
                                if (link.session.value === session) _health.value = Health.Live
                            }
                            // 底层接口要自己要消息:不 request 的话只送来第一条
                            call.request(1)
                        }

                        override fun onClose(status: Status, trailers: Metadata) {
                            Log.i(TAG, "对话流收尾:${status.code}${status.description.orEmpty().ifBlank { "" }}")
                            cont.resume(outcomeFrom(status, trailers, gotFirst.get())) {}
                        }
                    },
                    session.metadata(),
                )
                call.request(1)
                call.sendMessage(OpenConversationRequest.newBuilder().setLimit(limit).build())
                call.halfClose()
                cont.invokeOnCancellation { call.cancel("会话已换", null) }
            }
        } finally {
            gate.cancel()
            if (currentCall === call) currentCall = null
            synchronized(chatLock) {
                liveSession = null
                _live.value = null
            }
        }
    }

    /** 流上来的一条。会话已经换掉的(晚到的)不收:别把上一台 Mac 的写进来 */
    private fun receive(
        session: RemoteSession,
        event: ConversationEvent,
    ) {
        synchronized(chatLock) {
            if (link.session.value !== session) return
            val snapshot = event.kindCase == ConversationEvent.KindCase.SNAPSHOT
            // 手里刚换成别的 Mac 的(或清空了):零碎的改动没有可接的底,只认整份
            if (owner != session.token && !snapshot) return
            _chat.value = _chat.value.reduce(event)
            if (snapshot) {
                owner = session.token
                fresh = true
                liveSession = session
                _live.value = LiveMac(session.token, event.snapshot.generation.bootId)
            }
        }
    }

    /** chat 的一处改动(翻页的插入) */
    private fun updateChat(change: (ConversationState) -> ConversationState) {
        synchronized(chatLock) { _chat.value = change(_chat.value) }
    }

    private fun outcomeFrom(
        status: Status,
        trailers: Metadata,
        gotFirst: Boolean,
    ): StreamOutcome {
        val outcome: StreamOutcome =
            when (status.code) {
                // 契约:流不以 OK 收尾,客户端把 OK 当终态
                Status.Code.OK -> StreamOutcome.Terminal

                Status.Code.UNIMPLEMENTED -> StreamOutcome.MacTooOld

                Status.Code.UNAVAILABLE ->
                    if (reasonFrom(status, trailers) == "conversation_switched") {
                        StreamOutcome.Switched
                    } else {
                        StreamOutcome.Dropped(gotFirst)
                    }

                // 自己取消的(闸门、翻页游标过期、会话换了):没等到首条的按断开算,活过的当「换对话」立即重开
                // (会话换了的话外层循环自己会退出)
                Status.Code.CANCELLED ->
                    if (gotFirst) {
                        StreamOutcome.Switched
                    } else {
                        StreamOutcome.Dropped(gotFirst)
                    }

                else -> StreamOutcome.Dropped(gotFirst)
            }
        return outcome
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

    /**
     * 往前翻一页:带手里那份列表的代与最上面一行的行号,回更早的行(旧 → 新)与 more。
     * 翻页期间不重复触发;`cursor_expired` 重开对话流(这一页不算)。
     */
    suspend fun loadOlder(): Boolean {
        if (!historyInFlight.compareAndSet(false, true)) return false
        try {
            val session = link.session.value ?: return false
            if (liveSession !== session) return false
            val state = chat.value
            val firstId = state.rows.firstOrNull()?.id ?: return false
            if (!state.more) return false
            val request =
                HistoryRequest
                    .newBuilder()
                    .setGeneration(state.generation)
                    .setBeforeId(firstId)
                    .setLimit(limit)
                    .build()
            val result = unaryCall(session, ConversationServiceGrpc.getHistoryMethod(), request)
            val reply = result.message
            return when {
                result.status.isOk && reply != null -> {
                    Log.i(TAG, "翻页:${reply.rowsList.size} 条,more=${reply.more}")
                    updateChat { it.applyHistory(reply) }
                    true
                }

                reasonFrom(result.status, result.trailers) == "cursor_expired" -> {
                    Log.w(TAG, "翻页的游标过期,重开对话流")
                    currentCall?.cancel("翻页的游标过期", null)
                    false
                }

                else -> {
                    Log.w(TAG, "翻页失败:${result.status.code}")
                    false
                }
            }
        } finally {
            historyInFlight.set(false)
        }
    }

    /**
     * 发一句话:入口收下就算送到;那句话随后以行的插入从流上来。给了 [token] 就只发给那台 Mac。
     * [once]:没等到回执也不自己重发(Mac 可能正要忘掉这个编号,再发会执行第二回)
     */
    suspend fun send(
        text: String,
        clientRequestId: String,
        token: String? = null,
        once: Boolean = false,
        attachmentIds: List<String> = emptyList(),
    ): SendOutcome {
        val session = link.session.value ?: return SendOutcome.NotSent
        if (token != null && session.token != token) return SendOutcome.NotSent
        val request =
            SendRequest
                .newBuilder()
                .setText(text)
                .setClientRequestId(clientRequestId)
                .addAllAttachmentIds(attachmentIds)
                .build()
        // 超时或 UNAVAILABLE 用同一个编号重发,最多一次(服务端按编号去重)
        repeat(if (once) 1 else 2) { round ->
            val result = unaryCall(session, ConversationServiceGrpc.getSendMethod(), request)
            when {
                result.status.isOk -> {
                    Log.i(TAG, "发话已收下($clientRequestId)")
                    return SendOutcome.Delivered
                }
                result.status.code == Status.Code.INVALID_ARGUMENT -> {
                    Log.w(TAG, "发话被拒(bad_request):$clientRequestId")
                    return SendOutcome.Rejected(
                        result.status.description
                            .orEmpty()
                            .substringAfter(':', "")
                            .trim(),
                    )
                }

                errorReason(result.status, result.trailers) == "attachment_unavailable" -> {
                    Log.w(TAG, "附件编号用不了:$clientRequestId")
                    val gone = errorInfo(result.status, result.trailers)?.metadataMap?.get("attachment_ids").orEmpty()
                    return SendOutcome.AttachmentsGone(gone.split(',').map { it.trim() }.filter { it.isNotEmpty() }.toSet())
                }

                // 令牌、来源在门口就被挡下,没有执行;第二回才被挡的说不准(第一回可能已经送到)
                round == 0 && result.status.code in TURNED_AWAY -> return SendOutcome.NotSent
            }
        }
        Log.w(TAG, "发话没等到回执:$clientRequestId")
        return SendOutcome.Failed
    }

    /** 停止,等于 Mac 上按 Esc:幂等,没在跑也成功;失败用同一个调用重试一次 */
    suspend fun stop(): Boolean {
        val session = link.session.value ?: return false
        repeat(2) {
            val result = unaryCall(session, ConversationServiceGrpc.getStopMethod(), StopRequest.getDefaultInstance())
            if (result.status.isOk) {
                Log.i(TAG, "停止已收到")
                return true
            }
        }
        Log.w(TAG, "没停成(重试过一次)")
        return false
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

    private companion object {
        /** 首条整份至少带最后几行(0 = 服务端默认 50;翻页同值) */
        const val DEFAULT_LIMIT = 50

        /** 流式调用不设截止时间,自己加「首个事件 15 秒」闸门(common.proto 文件头) */
        const val FIRST_EVENT_TIMEOUT_MS = 15_000L

        /** 断开之后第一次歇多久,之后翻倍封顶(与连接的重试同量级) */
        const val REOPEN_BACKOFF_MS = 1_000L

        const val MAX_REOPEN_BACKOFF_MS = 15_000L

        /** 一元调用的截止时间(与对版本的 8 秒同量级) */
        const val CALL_TIMEOUT_MS = 8_000L

        /** Mac 在门口就挡下、没有执行的两种:令牌不对、来源不在准入网段(common.proto 的错误表) */
        val TURNED_AWAY = setOf(Status.Code.UNAUTHENTICATED, Status.Code.PERMISSION_DENIED)

        /** 诊断日志的 tag */
        const val TAG = "VelaChat"
    }
}
