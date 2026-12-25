package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 谁派了谁的几样零件(ADR-0044、docs/design/task-card.md「谁派了谁」):卡与详情共用 */

/** 「由…派出」「在等 N 件」这样的一行小字;[onClick] 给了就可点(详情里跳到上级) */
@Composable
internal fun TaskKinshipLine(
    text: String,
    modifier: Modifier = Modifier,
    color: Color = VelaColors.textSecondary,
    onClick: (() -> Unit)? = null,
) {
    val line: @Composable (Modifier) -> Unit = { lineModifier ->
        Text(text = text, style = VelaType.caption, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = lineModifier)
    }
    if (onClick == null) {
        line(modifier)
    } else {
        PressTarget(onClick = onClick, modifier = modifier) { line(Modifier) }
    }
}

/** 自己结束了、派出去的还有没做完的:一句话,下面「停掉这 N 件」,点两下才停([onStop] 不给就只出那句话,对话里的卡) */
@Composable
internal fun TaskLeftover(
    kinship: TaskKinship,
    onStop: (() -> Unit)?,
    modifier: Modifier = Modifier,
    stopping: Boolean = false,
) {
    val line = kinship.leftoverLine ?: return
    Column(modifier, verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp)) {
        TaskKinshipLine(line)
        if (onStop != null) {
            StopTwice(step = rememberTwoStep(), enabled = !stopping, onStop = onStop) { press ->
                CapsuleButton(text = kinship.stopLeftoverTitle, onClick = press, enabled = !stopping)
            }
        }
    }
}

/** 详情里「它派出的」一行:状态在前,点进那件的详情 */
@Composable
internal fun TaskChildRow(
    child: TaskKinship.Item,
    onOpen: () -> Unit,
    modifier: Modifier = Modifier,
) {
    PressTarget(onClick = onOpen, modifier = modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        ) {
            Text(text = child.columnLabel, style = VelaType.caption, color = VelaColors.textSecondary)
            Text(
                text = child.name,
                style = VelaType.body,
                color = VelaColors.primary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}
