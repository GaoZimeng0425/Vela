package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.Target
import com.gaozimeng.vela.android.data.splitTarget
import com.gaozimeng.vela.android.proto.GetVersionRequest
import com.gaozimeng.vela.android.proto.MetaServiceGrpc
import com.gaozimeng.vela.android.proto.VersionReply
import io.grpc.CallOptions
import io.grpc.Channel
import io.grpc.ClientCall
import io.grpc.ConnectivityState
import io.grpc.ManagedChannel
import io.grpc.Metadata
import io.grpc.Status
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit
import kotlin.coroutines.coroutineContext
import kotlin.coroutines.resume

/**
 * 手机到 Mac 的连接,走 gRPC(地址轮试自 herdr 的 GrpcBridgeClient 搬来,状态机按 Vela 重写)。
 *
 * 一次运行:按优先级挨个试配对里的地址,一个地址 [switchAfterMs] 内没连上就换下一个;
 * 连上后调一次 `GetVersion` 对版本,之后每隔 [probeEveryMs] 再对一次(看 Mac 还在不在、令牌还认不认)。
 * 一轮下来一个都没连上是 [LinkState.Unreachable],歇一阵重来,歇的时长从 [retryBackoffMs] 起翻倍、封顶 [maxBackoffMs]。
 * 再调一次 [start] 等于立刻重来,间隔从头算。
 *
 * Mac 的两种拒绝(proto/vela/remote/v1/common.proto 的错误表;这两个状态码在契约里各只有一种来源):
 * UNAUTHENTICATED 是令牌不对,进 [LinkState.TokenRejected] 就停下,等重新配对;
 * PERMISSION_DENIED 是来源地址不在准入网段,进 [LinkState.Refused] 留在这条通道上接着对,换网后自己恢复。
 */
class GrpcRemoteLink(
    private val scope: CoroutineScope,
    /** 某个地址对上了版本:记下来,下次排最前 */
    private val onAddressProven: suspend (address: String) -> Unit = {},
    /** 开一条到这个地址的通道;测试换成进程内的 */
    private val dial: (host: String, port: Int) -> ManagedChannel = ::openChannel,
    private val switchAfterMs: Long = SWITCH_AFTER_MS,
    private val probeEveryMs: Long = PROBE_EVERY_MS,
    private val retryBackoffMs: Long = RETRY_BACKOFF_MS,
    private val maxBackoffMs: Long = MAX_BACKOFF_MS,
    private val now: () -> Long = System::currentTimeMillis,
) : RemoteLink {
    /** 守一个地址的结局:换下一个地址,还是到此为止 */
    private enum class HoldOutcome {
        Rotate,
        Terminal,
    }

    /** 一次对版本的结果 */
    private sealed interface Probe {
        data class Ok(val version: VersionInfo) : Probe

        data object TokenRejected : Probe

        data class Refused(val reason: String) : Probe

        /** 其余的错:多半是连接断了(带上 gRPC 状态码,给日志) */
        data class Failed(val status: String) : Probe
    }

    private val _state = MutableStateFlow<LinkState>(LinkState.Unpaired)
    override val state: StateFlow<LinkState> = _state.asStateFlow()

    private val _session = MutableStateFlow<RemoteSession?>(null)
    override val session: StateFlow<RemoteSession?> = _session.asStateFlow()

    /** 在跑的那一轮;停的时候取消 */
    private var run: Job? = null

    override fun start(pairing: Pairing) {
        stopRun()
        run = scope.launch { serve(pairing) }
    }

    override fun stop() {
        Log.i(TAG, "停:不再连 Mac")
        stopRun()
        _state.value = LinkState.Unpaired
    }

    private fun stopRun() {
        run?.cancel()
        run = null
    }

    private suspend fun serve(pairing: Pairing) {
        var failedRounds = 0
        var backoff = retryBackoffMs
        while (coroutineContext.isActive) {
            for ((index, address) in pairing.hosts.withIndex()) {
                val target = splitTarget(address) ?: continue
                Log.i(TAG, "试地址 $address(第 ${index + 1}/${pairing.hosts.size} 个)")
                // 第一轮挨个报「正在连」;已经有一轮没成之后保持「连不上」,直到哪个地址真的连上
                if (failedRounds == 0) _state.value = LinkState.Connecting(address, index + 1, pairing.hosts.size)
                if (hold(pairing.token, address, target, index, pairing.hosts.size) == HoldOutcome.Terminal) return
            }
            failedRounds += 1
            _state.value = LinkState.Unreachable(pairing.hosts.size)
            Log.i(TAG, "${pairing.hosts.size} 个地址都没连上,歇 $backoff 毫秒再来")
            delay(backoff)
            backoff = (backoff * 2).coerceAtMost(maxBackoffMs)
        }
    }

    /** 守一个地址:连上就对版本,对不上或断了超过 [switchAfterMs] 就换下一个 */
    private suspend fun hold(
        token: String,
        address: String,
        target: Target,
        index: Int,
        total: Int,
    ): HoldOutcome {
        var channel: ManagedChannel? = null
        var published = false
        try {
            channel = dial(target.host, target.port)
            if (!awaitReady(channel, switchAfterMs)) {
                Log.i(TAG, "地址 $address $switchAfterMs 毫秒没就绪,换下一个")
                return HoldOutcome.Rotate
            }
            _state.value = LinkState.Connecting(address, index + 1, total)
            var since = 0L
            var failingSince = -1L
            while (coroutineContext.isActive) {
                when (val result = getVersion(channel, token)) {
                    is Probe.Ok -> {
                        failingSince = -1
                        if (since == 0L) {
                            since = now()
                            onAddressProven(address)
                            // 对上版本才算连上:对话流从这一刻起共用这条通道与令牌
                            _session.value = RemoteSession(channel, token)
                            published = true
                            Log.i(
                                TAG,
                                "会话发布($address):对上版本 ${result.version.appVersion}(构建 ${result.version.build}," +
                                    "契约 ${result.version.contract} 第 ${result.version.contractRevision} 版)",
                            )
                        }
                        _state.value = LinkState.Connected(address, result.version, since, now())
                        delay(probeEveryMs)
                    }

                    Probe.TokenRejected -> {
                        Log.w(TAG, "令牌被拒($address):Mac 不认这枚配对令牌,停下等重新配对")
                        _state.value = LinkState.TokenRejected(address)
                        return HoldOutcome.Terminal
                    }

                    is Probe.Refused -> {
                        Log.w(TAG, "来源被拒($address):${result.reason}")
                        failingSince = -1
                        _state.value = LinkState.Refused(address, result.reason)
                        delay(probeEveryMs)
                    }

                    is Probe.Failed -> {
                        // 连着的那头断了,或者通道是好的、调用却成不了:留在这个地址上等它恢复,
                        // 断了超过 switchAfterMs 才换下一个
                        Log.w(TAG, "对版本没成($address):${result.status}")
                        if (failingSince < 0) failingSince = now()
                        _state.value = LinkState.Connecting(address, index + 1, total)
                        val left = switchAfterMs - (now() - failingSince)
                        if (left <= 0) {
                            Log.i(TAG, "地址 $address 连不上超过 $switchAfterMs 毫秒,换下一个")
                            return HoldOutcome.Rotate
                        }
                        if (!awaitReady(channel, left)) return HoldOutcome.Rotate
                        delay(RETRY_PAUSE_MS)
                    }
                }
            }
            return HoldOutcome.Rotate
        } finally {
            // 离开这个地址:先停通道(在途调用一并取消),再撤会话
            channel?.shutdownNow()
            _session.value = null
            if (published) Log.i(TAG, "会话撤销($address)")
        }
    }

    /** 等通道就绪,最多 `timeoutMs`;期间通道状态每变一次醒来看一眼。刚开出来的通道是 IDLE,要主动要一次连接才会去连 */
    private suspend fun awaitReady(channel: ManagedChannel, timeoutMs: Long): Boolean {
        val deadline = now() + timeoutMs
        while (true) {
            val seen = channel.getState(true)
            if (seen == ConnectivityState.READY) return true
            val left = deadline - now()
            if (left <= 0) return false
            withTimeoutOrNull<Unit>(left) {
                suspendCancellableCoroutine { cont ->
                    channel.notifyWhenStateChanged(seen) {
                        if (cont.isActive) cont.resume(Unit)
                    }
                }
            } ?: return false
        }
    }

    /** 调一次 `GetVersion`,带截止时间;取消时把调用一并取消,不留占着的在途调用 */
    private suspend fun getVersion(channel: Channel, token: String): Probe =
        suspendCancellableCoroutine<Probe> { cont ->
            val call: ClientCall<GetVersionRequest, VersionReply> =
                channel.newCall(
                    MetaServiceGrpc.getGetVersionMethod(),
                    CallOptions.DEFAULT.withDeadlineAfter(PROBE_DEADLINE_SECONDS, TimeUnit.SECONDS),
                )
            call.start(
                object : ClientCall.Listener<VersionReply>() {
                    private var reply: VersionReply? = null

                    override fun onMessage(message: VersionReply) {
                        reply = message
                    }

                    override fun onClose(status: Status, trailers: Metadata) {
                        // 只在流收尾时恢复,回包先存着:消息到了之后流再断(状态不是 OK),或者 OK 却没有消息,都按没对上算。
                        // 收到消息就恢复一次、收尾再恢复一次的话,消息到了又来一个失败的状态就恢复两次,会抛异常
                        val message = reply
                        cont.resume(
                            if (status.isOk && message != null) Probe.Ok(message.toVersionInfo()) else probeFrom(status),
                        )
                    }
                },
                authMetadataFor(token),
            )
            // 底层接口要自己要消息:不 request 的话回包一直压着不送,调用只等到截止时间
            call.request(1)
            call.sendMessage(GetVersionRequest.getDefaultInstance())
            call.halfClose()
            cont.invokeOnCancellation { call.cancel("连接已停", null) }
        }

    private fun VersionReply.toVersionInfo() =
        VersionInfo(appVersion, build, contract, contractRevision)

    private fun probeFrom(status: Status): Probe =
        when (status.code) {
            Status.Code.UNAUTHENTICATED -> Probe.TokenRejected
            Status.Code.PERMISSION_DENIED ->
                Probe.Refused(status.description.orEmpty().substringAfter(':', "").trim().ifEmpty { DEFAULT_REFUSED_REASON })

            // MetaService 整个没注册:Mac 上的 Vela 比这一版旧
            Status.Code.UNIMPLEMENTED -> Probe.Refused(OLD_MAC_REASON)
            else -> Probe.Failed(status.code.toString())
        }

    private companion object {
        /** 一个地址这么久还没连上就换下一个(herdr 的取值) */
        const val SWITCH_AFTER_MS = 6_000L

        /** 连上之后多久再对一次版本 */
        const val PROBE_EVERY_MS = 20_000L

        /** 一次对版本最多等这么久(一元调用设截止时间快败) */
        const val PROBE_DEADLINE_SECONDS = 8L

        /** 一轮都没连上之后第一次歇多久,之后翻倍 */
        const val RETRY_BACKOFF_MS = 5_000L

        const val MAX_BACKOFF_MS = 30_000L

        /** 通道是好的、调用却成不了时,两次之间歇一下 */
        const val RETRY_PAUSE_MS = 1_000L

        /** 诊断日志的 tag */
        const val TAG = "VelaLink"

        const val DEFAULT_REFUSED_REASON = "Mac 不接受来自这个地址的连接"
        const val OLD_MAC_REASON = "Mac 上的 Vela 版本太旧,不支持手机遥控"
    }
}
