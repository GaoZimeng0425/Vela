package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.ApprovalHold
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 点了放行之后卡收成的那一行:「已放行 · 撤回」;发出去以后撤回收掉,等 Mac 的结局 */
@Composable
internal fun ApprovalHeldCard(
    hold: ApprovalHold,
    modifier: Modifier = Modifier,
) {
    val done =
        when (hold.decision) {
            ApprovalDecision.APPROVAL_DECISION_ALWAYS -> "已设为始终允许"
            ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION -> "本次一直同意"
            else -> "已放行"
        }
    GlassCard(modifier = modifier.fillMaxWidth()) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        ) {
            Column(Modifier.weight(1f)) {
                Text(text = done, style = VelaType.body, color = VelaColors.primary)
                // 连着放行几张时分得清是哪一张
                Text(
                    text = hold.card.command.ifBlank { hold.card.question }.withVisibleMarks(),
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            if (!hold.sending) CapsuleButton(text = "撤回", onClick = hold.undo)
        }
    }
}
