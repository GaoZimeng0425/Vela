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
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.SendState
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 没送到的那句底下写什么:走到哪一步、要不要你点(docs/design/chat-window.md「手机上的对话页」) */
fun pendingNote(send: PendingSend): String =
    when (send.state) {
        SendState.Queued -> if (send.firstSentAt == null || send.onlyOnce) "连上就发" else "没等到回音,会自动再发"
        SendState.Uploading -> "正在传附件 ${(send.progress * 100).toInt()}%"
        SendState.Sending -> "发送中"
        SendState.Stale -> "排了太久没自动发,点一下发出"
        SendState.Repaired -> "重新配对过,没自动发,点一下发出"
        SendState.Unsure -> "不确定送到没有,点一下再发一次"
        SendState.Rejected ->
            if (send.reason.isEmpty()) "Mac 没收下这句,点一下重发" else "Mac 没收下:${send.reason}。点一下重发"
    }

/** 要用户点一下才会再发的 */
private fun PendingSend.waitsForATap(): Boolean =
    when (state) {
        SendState.Queued, SendState.Uploading, SendState.Sending -> false
        SendState.Stale, SendState.Repaired, SendState.Unsure, SendState.Rejected -> true
    }

/** 说了、还没送到的那句:与送到的同一副气泡,底下一行说明;等你点的那几种点说明就再发,不在发的都能删掉 */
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
        Row(
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (send.waitsForATap()) {
                PressTarget(onClick = { onResend(send.requestId) }, modifier = Modifier.weight(1f, fill = false)) {
                    val neverSent = send.state == SendState.Stale || send.state == SendState.Repaired
                    val color = if (neverSent) VelaColors.textSecondary else VelaColors.red
                    Text(text = pendingNote(send), style = VelaType.caption, color = color)
                }
            } else {
                Text(
                    text = pendingNote(send),
                    style = VelaType.caption,
                    color = VelaColors.textTertiary,
                    // 「发送中」这行没有可点的字撑开高度,自己留出与下一句的间隔
                    modifier = Modifier.weight(1f, fill = false).padding(vertical = DesignTokens.Spacing.xs.dp),
                )
            }
            if (send.state != SendState.Sending) {
                PressTarget(onClick = { onDiscard(send.requestId) }) {
                    Text(text = "删掉", style = VelaType.caption, color = VelaColors.textSecondary)
                }
            }
        }
    }
}
