package com.gaozimeng.vela.android.ui

import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.ui.components.Tone

/** 连接状态给人看的三样:一句标题、一句说明、状态点的色调 */
data class LinkLabel(
    val title: String,
    val detail: String,
    val tone: Tone,
)

/**
 * 连接状态怎么说给人听。用词照 CONTEXT.md:「配对」「配对码」「「手机」页」;
 * 出错说出了什么(DESIGN.md「Voice & Content Strategy」的「空与错」)
 */
fun linkLabel(state: LinkState, now: Long = System.currentTimeMillis()): LinkLabel =
    when (state) {
        is LinkState.Unpaired -> LinkLabel("还没配对", "在 Mac 上打开 Vela 设置的「手机」页,扫那里的二维码", Tone.Idle)
        is LinkState.Connecting ->
            LinkLabel(
                "连接中",
                if (state.total > 1) {
                    "正在连 ${state.address}(第 ${state.index} 个地址,共 ${state.total} 个)"
                } else {
                    "正在连 ${state.address}"
                },
                Tone.Busy,
            )

        is LinkState.Connected -> LinkLabel("连着", "已连接 ${durationText(now - state.since)}", Tone.Ok)
        is LinkState.TokenRejected ->
            LinkLabel("配对已失效", "Mac 不再认这台手机。在 Mac 上打开 Vela 设置的「手机」页,重新扫码", Tone.Failed)
        is LinkState.Refused -> LinkLabel("Mac 不接受这个连接", state.reason, Tone.Failed)
        is LinkState.Unreachable ->
            LinkLabel(
                "连不上",
                if (state.tried > 1) {
                    "${state.tried} 个地址都试过了,都没连上。Mac 醒着、和手机在同一个网络里时会自动连上"
                } else {
                    "这个地址没连上。Mac 醒着、和手机在同一个网络里时会自动连上"
                },
                Tone.Failed,
            )
    }

/**
 * 对话页顶栏的状态:连接状态,加上对话流自己的事。Mac 太旧(对话服务整个没注册)时
 * 如实说、不重开;连接停了一瞬(退到后台)按「连接中」显示,与连接状态页同。
 */
fun chatStatusLabel(
    state: LinkState,
    health: ConversationStream.Health,
    now: Long = System.currentTimeMillis(),
): LinkLabel =
    when {
        health == ConversationStream.Health.MacTooOld ->
            LinkLabel("Mac 太旧", "Mac 上的 Vela 版本太旧,不支持手机遥控。把 Mac 上的 Vela 升级后,这里就能看到对话", Tone.Failed)

        else ->
            if (state == LinkState.Unpaired) {
                LinkLabel("连接中", "正在连 Mac", Tone.Busy)
            } else {
                linkLabel(state, now)
            }
    }

/** 过了多久,照 DESIGN.md「Voice」的时间写法:不到一分钟写秒,再往上最多两节 */
fun durationText(millis: Long): String {
    val totalSeconds = (millis / 1000).coerceAtLeast(0)
    val hours = totalSeconds / 3600
    val minutes = totalSeconds / 60 % 60
    val seconds = totalSeconds % 60
    return when {
        totalSeconds < 60 -> "$totalSeconds 秒"
        hours > 0 -> "$hours 时 $minutes 分"
        else -> "$minutes 分 $seconds 秒"
    }
}
