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
 * 「连接设备」页怎么说连接状态。用词照 CONTEXT.md:「配对」「配对码」「「手机」页」;
 * 出错说出了什么(DESIGN.md「Voice & Content Strategy」的「空与错」)。
 * [LinkState.Unpaired] 在配对过之后只出现在退到后台的那一瞬,按正在连说
 */
fun linkLabel(state: LinkState, now: Long = System.currentTimeMillis()): LinkLabel =
    when (state) {
        LinkState.Unpaired, is LinkState.Connecting ->
            LinkLabel("正在连接", "正在找这台 Mac,它的几个地址一起试", Tone.Busy)

        is LinkState.Connected -> LinkLabel("已连接", "说的话、任务和放行都走这台 Mac", Tone.Ok)

        LinkState.Disconnected ->
            LinkLabel("已断开", "点「连上」之前,手机不会自己连回去,也收不到放行的通知", Tone.Idle)

        is LinkState.TokenRejected ->
            LinkLabel("配对已失效", "Mac 不再认这台手机。在 Mac 上打开 Vela 设置的「手机」页,重新扫码", Tone.Failed)

        is LinkState.Refused -> LinkLabel("Mac 不接受这个连接", state.reason, Tone.Failed)

        is LinkState.Unreachable -> {
            val online = state.lastOnlineAt?.let { "${agoText(now - it)}还在线。" }.orEmpty()
            LinkLabel("连不上", "${online}Mac 醒着、和手机在同一个网络里时会自动连上", Tone.Failed)
        }
    }

/** 对话页顶栏的那一句([LinkLabel.detail]):短,不跳数字。对话服务整个没注册时如实说 Mac 太旧 */
fun chatStatusLabel(
    state: LinkState,
    health: ConversationStream.Health,
    now: Long = System.currentTimeMillis(),
): LinkLabel {
    val label = linkLabel(state, now)
    return when {
        health == ConversationStream.Health.MacTooOld -> LinkLabel("Mac 太旧", "Mac 上的 Vela 太旧,升级后才能看对话", Tone.Failed)
        state is LinkState.Unreachable && state.lastOnlineAt != null ->
            label.copy(detail = "连不上 · ${agoText(now - state.lastOnlineAt)}还在线")
        state is LinkState.TokenRejected -> label.copy(detail = "配对已失效,要重新扫码")
        label.tone == Tone.Busy -> label.copy(detail = "正在连接…")
        else -> label.copy(detail = label.title)
    }
}

/**
 * 列表空着的时候写什么。[known]:知道这场对话里有什么(连上过,或摆着上次存的那份)。
 * 还不知道的时候不能说「还没有消息」
 */
fun emptyChatText(
    known: Boolean,
    state: LinkState,
): String =
    when {
        known -> "还没有消息。在 Mac 上说一句,或在这里说一句,就开始了。"
        state == LinkState.Disconnected -> "已断开。点上面的名字,再点「连上」,就能看到对话。"
        state is LinkState.Connected -> "正在取对话…"
        linkLabel(state).tone == Tone.Failed -> "连不上 Mac。连上之后,对话会出现在这里。"
        else -> "正在连 Mac…"
    }

/** 多久以前:只到分钟,免得数字一直跳 */
fun agoText(millis: Long): String {
    val minutes = millis / 60_000
    return when {
        minutes < 1 -> "刚刚"
        minutes < 60 -> "$minutes 分钟前"
        minutes < 24 * 60 -> "${minutes / 60} 小时前"
        else -> "${minutes / (24 * 60)} 天前"
    }
}
