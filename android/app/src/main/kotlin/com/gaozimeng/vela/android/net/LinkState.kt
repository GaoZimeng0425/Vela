package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import io.grpc.CallOptions
import io.grpc.ClientCall
import io.grpc.ManagedChannel
import io.grpc.Metadata
import io.grpc.MethodDescriptor
import kotlinx.coroutines.flow.StateFlow

/** 连上之后对到的那一次版本 */
data class VersionInfo(
    val appVersion: String,
    val build: String,
    val contract: String,
    val contractRevision: Int,
)

/**
 * 手机到 Mac 这条连接的状态。「连接设备」页与顶栏照它显示(文案在 ui/LinkLabel.kt)。
 * `address` 是正在连或连上的那个地址 `host:port`
 */
sealed interface LinkState {
    /** 没配对,或者退到后台时不连了 */
    data object Unpaired : LinkState

    /** 用户点了「断开」:配对还在,不会自己连回去。连接本身不报这个状态,由视图模型按配对给出 */
    data object Disconnected : LinkState

    /** 正在连这个地址(第 `index` 个,一共 `total` 个) */
    data class Connecting(val address: String, val index: Int, val total: Int) : LinkState

    /**
     * 连着:刚刚对过版本。`since` 是这一轮里第一次对上的时刻,`checkedAt` 是最近一次对上的时刻
     * (都是墙上时钟,毫秒)。每对一次换一个新值
     */
    data class Connected(
        val address: String,
        val version: VersionInfo,
        val since: Long,
        val checkedAt: Long,
    ) : LinkState

    /** Mac 不认这枚令牌(被重置了):只能重新配对 */
    data class TokenRejected(val address: String) : LinkState

    /** Mac 收到了、但不接受这个来源;原因由 Mac 给 */
    data class Refused(val address: String, val reason: String) : LinkState

    /**
     * `tried` 个地址都试过,一个都没连上。会接着重试。
     * 这次开着应用时连上过的,`lastOnlineAt` 是断开的时刻;`asOf` 隔一阵换一个新值,界面上的「几分钟前还在线」跟着走
     * (两样都是墙上时钟,毫秒,由 [steady] 补上)
     */
    data class Unreachable(
        val tried: Int,
        val lastOnlineAt: Long? = null,
        val asOf: Long = 0,
    ) : LinkState
}

/** 手机到 Mac 的这条连接:配对之后开,退到后台或解除配对时关 */
interface RemoteLink {
    val state: StateFlow<LinkState>

    /**
     * 现在这条连着的会话,对话流从这里共用连接(任意时刻只留一条连接):
     * 对上版本(进入 [LinkState.Connected])时发布,离开这个地址(换地址、停止、终端态)时
     * 先停掉旧通道(在途调用一并取消)再回 null。连回同一个地址也是新的一份。
     */
    val session: StateFlow<RemoteSession?>

    /** 用这份配对连。已经在连时等于立刻重来一次(重试的间隔从头算) */
    fun start(pairing: Pairing)

    /** 不连了 */
    fun stop()
}

/**
 * 一段连着的会话:一条通道与一枚令牌。对话流、翻页、发话都从它建调用,
 * 每次调用把 [metadata] 带上(`authorization` = 令牌,`Transport.kt` 的约定)。
 * 通道由连接管:离开这个地址时 `shutdownNow()`,这里的在途调用一并取消。
 */
class RemoteSession(
    val channel: ManagedChannel,
    val token: String,
) {
    /** 在这条会话的通道上建一个调用;`start(listener, headers)` 时把 [metadata] 递进去 */
    fun <ReqT, RespT> newCall(
        method: MethodDescriptor<ReqT, RespT>,
        options: CallOptions = CallOptions.DEFAULT,
    ): ClientCall<ReqT, RespT> = channel.newCall(method, options)

    /** 这次调用要带的鉴权 metadata */
    fun metadata(): Metadata = authMetadataFor(token)
}
