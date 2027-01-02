package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.SendState
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 没送到的那句底下写什么:走到哪一步、要不要你点(docs/design/chat-window.md「手机上的对话页」) */
fun pendingNote(send: PendingSend): String =
    when (send.state) {
        SendState.Queued -> if (send.firstSentAt == null || send.onlyOnce) "连上就发" else "没等到回音,会自动再发"
        SendState.Uploading -> "正在传附件 ${(send.progress * 100).toInt()}%"
        SendState.Sending -> "发送中"
        SendState.Stale -> "排了太久没自动发"
        SendState.Repaired -> "重新配对过,没自动发"
        SendState.Unsure -> "不确定送到没有"
        SendState.Rejected -> if (send.reason.isEmpty()) "Mac 没收下这句" else "Mac 没收下:${send.reason}"
    }

/** 要用户点一下才会再发的,那粒按钮写什么;自己会发的是 null */
private fun resendLabel(state: SendState): String? =
    when (state) {
        SendState.Queued, SendState.Uploading, SendState.Sending -> null
        SendState.Stale, SendState.Repaired -> "发出"
        SendState.Unsure, SendState.Rejected -> "重发"
    }

/** 说了、还没送到的那句:与送到的同一副气泡,底下一行说明;等你点的那几种后面有「发出」「重发」,不在发的都能删除 */
@Composable
internal fun PendingBubble(
    send: PendingSend,
    onResend: (String) -> Unit,
    onDiscard: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(modifier.fillMaxWidth(), horizontalAlignment = Alignment.End) {
        UserBubble(
            text = send.text,
            sourceLabel = null,
            markLabel = null,
            attachments = { if (send.attachments.isNotEmpty()) PendingAttachments(send.attachments) },
            // 还没送到的没法复制(上面没人接):不摆「复制」
            copy = null,
        )
        PendingLine(send, onResend, onDiscard)
    }
}

/** 气泡底下那一行:走到哪一步,后面是能对它做的事。删除找不回来,就地点两下 */
@Composable
private fun PendingLine(
    send: PendingSend,
    onResend: (String) -> Unit,
    onDiscard: (String) -> Unit,
) {
    val resend = resendLabel(send.state)
    // 排了太久、重新配对这两种还没发过,不是出错
    val color =
        when (send.state) {
            SendState.Queued, SendState.Uploading, SendState.Sending -> VelaColors.textTertiary
            SendState.Stale, SendState.Repaired -> VelaColors.textSecondary
            SendState.Unsure, SendState.Rejected -> VelaColors.red
        }
    Row(
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = pendingNote(send),
            style = VelaType.caption,
            color = color,
            // 「发送中」这行没有按钮撑开高度,自己留出与下一句的间隔
            modifier = Modifier.weight(1f, fill = false).padding(vertical = DesignTokens.Spacing.xs.dp),
        )
        if (resend != null) {
            PendingAction(resend, spoken = "$resend:${send.text}", VelaColors.primary) { onResend(send.requestId) }
        }
        if (send.state != SendState.Sending) {
            val step = rememberTwoStep()
            val haptics = rememberHaptics()
            val label = if (step.armed) DISCARD_FOR_REAL else "删除…"
            PendingAction(label, spoken = "$label:${send.text}", if (step.armed) VelaColors.red else VelaColors.textSecondary) {
                haptics.tick()
                if (step.press()) onDiscard(send.requestId)
            }
        }
    }
}

@Composable
private fun PendingAction(
    label: String,
    spoken: String,
    color: Color,
    onClick: () -> Unit,
) {
    PressTarget(onClick = onClick, modifier = Modifier.semantics { contentDescription = spoken }) {
        Text(text = label, style = VelaType.caption, color = color)
    }
}

/** 删除没送到的那句,第二下写的字 */
internal const val DISCARD_FOR_REAL = "真的删除"
