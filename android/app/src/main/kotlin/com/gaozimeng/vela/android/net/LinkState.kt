package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import kotlinx.coroutines.flow.StateFlow

/** 连上之后对到的那一次版本 */
data class VersionInfo(
    val appVersion: String,
    val build: String,
    val contract: String,
    val contractRevision: Int,
)

/**
 * 手机到 Mac 这条连接的状态。连接状态页照它显示(文案在 ui/LinkLabel.kt)。
 * `address` 是正在连或连上的那个地址 `host:port`
 */
sealed interface LinkState {
    /** 没配对,或者退到后台时不连了 */
    data object Unpaired : LinkState

    /** 正在连这个地址(第 `index` 个,一共 `total` 个) */
    data class Connecting(val address: String, val index: Int, val total: Int) : LinkState

    /**
     * 连着:刚刚对过版本。`since` 是这一轮里第一次对上的时刻,`checkedAt` 是最近一次对上的时刻
     * (都是墙上时钟,毫秒)。每对一次换一个新值,界面上的「已连接多久」跟着走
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

    /** `tried` 个地址都试过,一个都没连上。会接着重试 */
    data class Unreachable(val tried: Int) : LinkState
}

/** 手机到 Mac 的这条连接:配对之后开,退到后台或解除配对时关 */
interface RemoteLink {
    val state: StateFlow<LinkState>

    /** 用这份配对连。已经在连时等于立刻重来一次(重试的间隔从头算) */
    fun start(pairing: Pairing)

    /** 不连了 */
    fun stop()
}
