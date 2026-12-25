package com.gaozimeng.vela.android.net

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
import kotlinx.coroutines.suspendCancellableCoroutine
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

/** 一次对版本的结果 */
internal sealed interface Probe {
    data class Ok(val version: VersionInfo) : Probe

    data object TokenRejected : Probe

    data class Refused(val reason: String) : Probe

    /** 其余的错:多半是连接断了(带上 gRPC 状态码,给日志) */
    data class Failed(val status: Status.Code) : Probe
}

/** 等通道就绪。刚开出来的通道是 IDLE,要主动要一次连接才会去连;等多久由调用方限 */
internal suspend fun ManagedChannel.awaitReady() {
    while (true) {
        val seen = getState(true)
        if (seen == ConnectivityState.READY) return
        awaitChangeFrom(seen)
    }
}

/** 等通道离开 [seen] 这个状态 */
internal suspend fun ManagedChannel.awaitChangeFrom(seen: ConnectivityState) =
    suspendCancellableCoroutine { cont ->
        notifyWhenStateChanged(seen) { if (cont.isActive) cont.resume(Unit) }
    }

/** 调一次 `GetVersion`,带截止时间;取消时把调用一并取消,不留占着的在途调用 */
internal suspend fun probeVersion(
    channel: Channel,
    token: String,
    deadlineMs: Long,
): Probe =
    suspendCancellableCoroutine { cont ->
        val call: ClientCall<GetVersionRequest, VersionReply> =
            channel.newCall(
                MetaServiceGrpc.getGetVersionMethod(),
                CallOptions.DEFAULT.withDeadlineAfter(deadlineMs, TimeUnit.MILLISECONDS),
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

private fun VersionReply.toVersionInfo() = VersionInfo(appVersion, build, contract, contractRevision)

private fun probeFrom(status: Status): Probe =
    when (status.code) {
        Status.Code.UNAUTHENTICATED -> Probe.TokenRejected

        Status.Code.PERMISSION_DENIED ->
            Probe.Refused(status.description.orEmpty().substringAfter(':', "").trim().ifEmpty { DEFAULT_REFUSED_REASON })

        // MetaService 整个没注册:Mac 上的 Vela 比这一版旧
        Status.Code.UNIMPLEMENTED -> Probe.Refused(OLD_MAC_REASON)

        else -> Probe.Failed(status.code)
    }

private const val DEFAULT_REFUSED_REASON = "Mac 不接受来自这个地址的连接"
private const val OLD_MAC_REASON = "Mac 上的 Vela 版本太旧,不支持手机遥控"
