package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.proto.Push
import com.gaozimeng.vela.android.proto.PushEvent
import com.gaozimeng.vela.android.proto.PushServiceGrpc
import com.gaozimeng.vela.android.proto.WatchPushesRequest
import io.grpc.ClientCall
import io.grpc.Metadata
import io.grpc.Status
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.coroutineContext

/**
 * 推送流(ADR-0059):在连接的会话([RemoteSession])上开一条 `PushService.Watch`。跟着前台服务自己的连接走,
 * 不随界面进退。首条必为整份(snapshot,Mac 上最近 10 分钟内推的),之后是新推的(posted);每一条都经 [pushes]
 * 送出去——整份里的也送:弹没弹过由听的一方([com.gaozimeng.vela.android.service.PushWatch])按编号认。
 *
 * 收尾的读法照 `common.proto` 的错误表:流以 UNAVAILABLE(`stream_cancelled`)收尾后退避重开(节奏照 [ApprovalStream]);
 * UNIMPLEMENTED(Mac 太旧,没有推送服务)不重开;OK 当终态。
 */
class PushStream(
    private val scope: CoroutineScope,
    private val link: RemoteLink,
    /** 首条整份多久没等到就当这条流断了 */
    private val firstEventTimeoutMs: Long = FIRST_EVENT_TIMEOUT_MS,
    /** 断开之后第一次歇多久,之后翻倍 */
    private val reopenBackoffMs: Long = REOPEN_BACKOFF_MS,
    private val maxReopenBackoffMs: Long = MAX_REOPEN_BACKOFF_MS,
) {
    /** 一条流收尾的读法 */
    private sealed interface StreamOutcome {
        /** 其余断开:退避重开;`gotFirst` 说这条流活过没有(活过的,退避从头算) */
        data class Dropped(val gotFirst: Boolean) : StreamOutcome

        /** UNIMPLEMENTED:Mac 太旧,不重开 */
        data object MacTooOld : StreamOutcome

        /** OK 收尾(契约说不会有)等终态:不再重开 */
        data object Terminal : StreamOutcome
    }

    private val _pushes = MutableSharedFlow<Push>(extraBufferCapacity = PUSH_BUFFER)

    /** 收到的每一条推送(整份里的与之后新推的),按先后 */
    val pushes: SharedFlow<Push> = _pushes.asSharedFlow()

    @Volatile
    private var currentCall: ClientCall<*, *>? = null

    init {
        scope.launch { watchSession() }
    }

    private suspend fun watchSession() {
        coroutineScope {
            var current: Job? = null
            link.session.collect { session ->
                // 新的开之前先等旧的停下:取消是合作的,不等它真的停下会与新的那条交错收尾
                current?.cancelAndJoin()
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
                    if (outcome.gotFirst) backoff = reopenBackoffMs
                    Log.i(TAG, "推送流断了,$backoff 毫秒后重开")
                    delay(backoff)
                    backoff = (backoff * 2).coerceAtMost(maxReopenBackoffMs)
                }

                StreamOutcome.MacTooOld -> {
                    Log.i(TAG, "Mac 上的 Vela 太旧(没有推送服务),定时的事做完不会有通知")
                    return
                }

                StreamOutcome.Terminal -> {
                    Log.w(TAG, "推送流以 OK 收尾(契约说不该有),不再重开")
                    return
                }
            }
        }
    }

    /** 开一条流,挂起等它收尾。协程只在 `onClose` 一处恢复(消息到了之后流再断的窄窗口里,收两次会抛异常) */
    private suspend fun openStream(session: RemoteSession): StreamOutcome {
        val call = session.newCall(PushServiceGrpc.getWatchMethod())
        currentCall = call
        val gotFirst = AtomicBoolean(false)
        Log.i(TAG, "开推送流")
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
                    object : ClientCall.Listener<PushEvent>() {
                        override fun onMessage(message: PushEvent) {
                            gotFirst.set(true)
                            receive(message)
                            // 底层接口要自己要消息:不 request 的话只送来第一条
                            call.request(1)
                        }

                        override fun onClose(status: Status, trailers: Metadata) {
                            Log.i(TAG, "推送流收尾:${status.code}")
                            cont.resume(outcomeFrom(status, gotFirst.get())) {}
                        }
                    },
                    session.metadata(),
                )
                call.request(1)
                call.sendMessage(WatchPushesRequest.getDefaultInstance())
                call.halfClose()
                cont.invokeOnCancellation { call.cancel("会话已换", null) }
            }
        } finally {
            gate.cancel()
            if (currentCall === call) currentCall = null
        }
    }

    /** 整份里的按先后送,新推的送;日志不带正文 */
    private fun receive(event: PushEvent) {
        when (event.kindCase) {
            PushEvent.KindCase.SNAPSHOT -> event.snapshot.pushesList.forEach { _pushes.tryEmit(it) }
            PushEvent.KindCase.POSTED -> _pushes.tryEmit(event.posted)
            else -> Unit
        }
    }

    private fun outcomeFrom(
        status: Status,
        gotFirst: Boolean,
    ): StreamOutcome =
        when (status.code) {
            Status.Code.OK -> StreamOutcome.Terminal
            Status.Code.UNIMPLEMENTED -> StreamOutcome.MacTooOld
            else -> StreamOutcome.Dropped(gotFirst)
        }

    private companion object {
        /** 流式调用不设截止时间,自己加「首个事件 15 秒」闸门(common.proto 文件头) */
        const val FIRST_EVENT_TIMEOUT_MS = 15_000L

        /** 断开之后第一次歇多久,之后翻倍封顶(与放行流同节奏) */
        const val REOPEN_BACKOFF_MS = 1_000L

        const val MAX_REOPEN_BACKOFF_MS = 15_000L

        /** 攒着还没被听方取走的上限:听方只做「记编号、弹通知」,平时是空的 */
        const val PUSH_BUFFER = 64

        /** 诊断日志的 tag */
        const val TAG = "VelaPush"
    }
}
