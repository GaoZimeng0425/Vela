package com.gaozimeng.vela.android.net

import android.util.Log
import io.grpc.CallOptions
import io.grpc.ClientCall
import io.grpc.Metadata
import io.grpc.MethodDescriptor
import io.grpc.Status
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.coroutineContext

/** 一元调用收尾时的样子 */
class UnaryResult(
    val status: Status,
    val trailers: Metadata?,
)

/**
 * 放行流与提问流共用的两样:跟着连接会话走的服务端流(首个事件闸门、断了退避重开),与带截止时间、
 * 可重发一次的一元调用。收尾的读法照 `common.proto` 的错误表:UNAVAILABLE 与其余断开退避重开,
 * UNIMPLEMENTED(Mac 太旧)不重开,OK 当终态。
 */
internal class WatchCalls(
    private val scope: CoroutineScope,
    private val link: RemoteLink,
    /** 诊断日志的 tag 与这条流的叫法 */
    private val tag: String,
    private val label: String,
    /** 首条多久没等到就当这条流断了 */
    private val firstEventTimeoutMs: Long,
    /** 断开之后第一次歇多久,之后翻倍 */
    private val reopenBackoffMs: Long,
    private val maxReopenBackoffMs: Long,
    /** 一元调用的截止时间 */
    private val callTimeoutMs: Long,
) {
    /** 一条流收尾的读法 */
    private sealed interface StreamOutcome {
        /** 其余断开:退避重开;`gotFirst` 说这条流活过没有(活过的,退避从头算) */
        data class Dropped(val gotFirst: Boolean) : StreamOutcome

        /** UNIMPLEMENTED:Mac 太旧,不重开 */
        data object MacTooOld : StreamOutcome

        /** OK 收尾(契约说不会有):终态,不再重开 */
        data object Terminal : StreamOutcome
    }

    /** 会话来了开流,会话没了收尾;每条事件交给 [onEvent](在 gRPC 的回调线程上) */
    fun <ReqT, EventT> watch(
        method: MethodDescriptor<ReqT, EventT>,
        request: ReqT,
        onEvent: (EventT) -> Unit,
    ): Job =
        scope.launch {
            coroutineScope {
                var current: Job? = null
                link.session.collect { session ->
                    // 新的开之前先取消旧的
                    current?.cancel()
                    current = session?.let { launch { runSession(it, method, request, onEvent) } }
                }
            }
        }

    /** 守一个会话:开流,断了退避重开,直到会话没了 */
    private suspend fun <ReqT, EventT> runSession(
        session: RemoteSession,
        method: MethodDescriptor<ReqT, EventT>,
        request: ReqT,
        onEvent: (EventT) -> Unit,
    ) {
        var backoff = reopenBackoffMs
        while (coroutineContext.isActive && link.session.value === session) {
            when (val outcome = openStream(session, method, request, onEvent)) {
                is StreamOutcome.Dropped -> {
                    // 流活过又断的,退避从头算
                    if (outcome.gotFirst) backoff = reopenBackoffMs
                    Log.i(tag, "${label}断了,$backoff 毫秒后重开")
                    delay(backoff)
                    backoff = (backoff * 2).coerceAtMost(maxReopenBackoffMs)
                }

                StreamOutcome.MacTooOld -> {
                    Log.w(tag, "Mac 上的 Vela 太旧(${label}的服务没注册),不重开")
                    return
                }

                StreamOutcome.Terminal -> {
                    Log.w(tag, "${label}以 OK 收尾(契约说不该有),不再重开")
                    return
                }
            }
        }
    }

    /**
     * 开一条流,挂起等它收尾。协程只在 `onClose` 一处恢复(消息到了之后流再断的窄窗口里,
     * 收两次会抛异常,照对话流的做法)。
     */
    private suspend fun <ReqT, EventT> openStream(
        session: RemoteSession,
        method: MethodDescriptor<ReqT, EventT>,
        request: ReqT,
        onEvent: (EventT) -> Unit,
    ): StreamOutcome {
        val call = session.newCall(method)
        val gotFirst = AtomicBoolean(false)
        val startedAtNanos = System.nanoTime()
        Log.i(tag, "开$label")
        // 首个事件的闸门:到点没等到就取消,按断开处理
        val gate =
            scope.launch {
                delay(firstEventTimeoutMs)
                if (!gotFirst.get()) {
                    Log.w(tag, "$firstEventTimeoutMs 毫秒没等到首个事件,取消这条流")
                    call.cancel("首个事件超时", null)
                }
            }
        try {
            return suspendCancellableCoroutine { cont ->
                call.start(
                    object : ClientCall.Listener<EventT>() {
                        override fun onMessage(message: EventT) {
                            if (gotFirst.compareAndSet(false, true)) {
                                Log.i(tag, "首条事件到达,距开流 ${(System.nanoTime() - startedAtNanos) / 1_000_000} 毫秒")
                            }
                            onEvent(message)
                            // 底层接口要自己要消息:不 request 的话只送来第一条
                            call.request(1)
                        }

                        override fun onClose(status: Status, trailers: Metadata) {
                            Log.i(tag, "${label}收尾:${status.code}${status.description.orEmpty()}")
                            cont.resume(outcomeFrom(status, gotFirst.get())) {}
                        }
                    },
                    session.metadata(),
                )
                call.request(1)
                call.sendMessage(request)
                call.halfClose()
                cont.invokeOnCancellation { call.cancel("会话已换", null) }
            }
        } finally {
            gate.cancel()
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

    /** 一元调用,带截止时间快败;超时或 UNAVAILABLE 用同一个请求重发一次。null = 这时没连着 */
    suspend fun <ReqT, RespT> unaryRetryingOnce(
        method: MethodDescriptor<ReqT, RespT>,
        request: ReqT,
    ): UnaryResult? {
        val session = link.session.value ?: return null
        val first = unaryCall(session, method, request)
        val retry = first.status.code == Status.Code.DEADLINE_EXCEEDED || first.status.code == Status.Code.UNAVAILABLE
        return if (retry) unaryCall(session, method, request) else first
    }

    private suspend fun <ReqT, RespT> unaryCall(
        session: RemoteSession,
        method: MethodDescriptor<ReqT, RespT>,
        request: ReqT,
    ): UnaryResult =
        suspendCancellableCoroutine { cont ->
            val call =
                session.newCall(method, CallOptions.DEFAULT.withDeadlineAfter(callTimeoutMs, TimeUnit.MILLISECONDS))
            call.start(
                object : ClientCall.Listener<RespT>() {
                    // 只在流收尾时恢复:消息到了之后流再断不会恢复两次
                    override fun onClose(status: Status, trailers: Metadata) {
                        cont.resume(UnaryResult(status, trailers)) {}
                    }
                },
                session.metadata(),
            )
            call.request(1)
            call.sendMessage(request)
            call.halfClose()
            cont.invokeOnCancellation { call.cancel("已取消", null) }
        }
}
