package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.tasks.currentStepText
import com.gaozimeng.vela.android.tasks.stepSummary
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.RowArrow
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 详情页最上面那一块:没结束写「现在」这一步,结束了写结论或失败那句 */
@Composable
internal fun TaskNowCard(
    card: TaskCard,
    kinship: TaskKinship,
    modifier: Modifier = Modifier,
) {
    val unfinished = isUnfinished(card.column)
    val failure = if (card.hasFailure()) card.failure.text else ""
    val text =
        if (unfinished) {
            kinship.waitingLine ?: currentStepText(card)
                ?: if (card.column == TaskColumn.TASK_COLUMN_DISPATCHED) "排着队,还没开始" else "正在想下一步"
        } else {
            failure.ifEmpty { card.conclusion.ifEmpty { card.columnLabel } }
        }
    GlassCard(modifier.fillMaxWidth()) {
        Text(text = if (unfinished) "现在" else "结果", style = VelaType.caption, color = VelaColors.textSecondary)
        Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
        Text(
            text = text,
            style = VelaType.bodyStrong,
            color = if (!unfinished && failure.isNotEmpty()) VelaColors.red else VelaColors.primary,
        )
    }
}

/** 收成几句的步骤:整块点得开、收得起,[expanded] 时下面另有逐步那一列 */
@Composable
internal fun TaskStepsCard(
    card: TaskCard,
    expanded: Boolean,
    onToggle: () -> Unit,
    modifier: Modifier = Modifier,
    /** 整份还没取到:手里只有最近的几步,句子要说明 */
    partial: Boolean = false,
) {
    PressTarget(onClick = onToggle, modifier = modifier.fillMaxWidth(), onClickLabel = if (expanded) "收起" else "看每一步") {
        GlassCard(Modifier.fillMaxWidth()) {
            TaskSectionHeader(text = "步骤", count = card.stepCount)
            if (partial && card.stepsList.size < card.stepCount) {
                Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                Text(text = "最近 ${card.stepsList.size} 步:", style = VelaType.caption, color = VelaColors.textSecondary)
            }
            stepSummary(card.stepsList).forEach {
                Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                Text(text = it, style = VelaType.body, color = VelaColors.primary)
            }
            Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(text = if (expanded) "收起" else "看每一步", style = VelaType.caption, color = VelaColors.textTertiary)
                RowArrow(open = expanded)
            }
        }
    }
}
