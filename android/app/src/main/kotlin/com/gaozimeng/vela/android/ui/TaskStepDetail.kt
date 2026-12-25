package com.gaozimeng.vela.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.tasks.TaskStepDetail
import com.gaozimeng.vela.android.tasks.stepUsageLine
import com.gaozimeng.vela.android.ui.components.BottomPanel
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.PROGRESS_THRESHOLD
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaSpatialSlow

/**
 * 步全文的底部弹层:身后先压暗(玻璃的压暗那档),面板([BottomPanel])从底上升起;
 * 全文可以选,下面一行那一步的用量(没报不出)。点身后的暗处、右上角或返回键收掉。
 * [risen] 是升起来了多少,身后的暗跟着它走;开合由 [TaskStepDetailHost] 管。
 */
@Composable
fun TaskStepDetailSheet(
    detail: TaskStepDetail,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    risen: () -> Float = { 1f },
) {
    // 面板上横着拖是选字、滚字,不是把底下整页拖回去
    Box(modifier.fillMaxSize().pointerInput(Unit) { detectHorizontalDragGestures { _, _ -> } }) {
        // 身后的暗:玻璃压暗最深的那一档,不用新造数
        Box(
            Modifier
                .matchParentSize()
                .graphicsLayer { alpha = risen().coerceIn(0f, 1f) }
                .background(Color(DesignTokens.Colors.Glass.shadeBottom))
                .clickable(onClick = onClose),
        )
        BottomPanel(
            modifier = Modifier.align(Alignment.BottomCenter).fillMaxHeight(0.7f),
            risen = risen,
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(text = "这一步的全文", style = VelaType.bodyStrong, color = VelaColors.primary, modifier = Modifier.weight(1f))
                IconAction(icon = MaterialSymbols.Close, contentDescription = "收起", onClick = onClose)
            }
            Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
            if (detail.loading) {
                Text(text = "读取中…", style = VelaType.body, color = VelaColors.textSecondary)
            } else {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    SelectionContainer {
                        Text(text = detail.text, style = VelaType.mono, color = VelaColors.primary)
                    }
                    if (detail.usage != null) {
                        Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                        Text(text = stepUsageLine(detail.usage), style = VelaType.caption, color = VelaColors.textTertiary)
                    }
                    Spacer(Modifier.height(DesignTokens.Spacing.xxl.dp))
                }
            }
        }
    }
}

/** 步全文的开合:[detail] 来了升起,收了落下去再撤(落的时候留着最后的样子);开着时返回键先收它 */
@Composable
internal fun TaskStepDetailHost(
    detail: TaskStepDetail?,
    onClose: () -> Unit,
) {
    val last = remember { mutableStateOf(detail) }
    if (detail != null) last.value = detail
    val risen by animateFloatAsState(if (detail != null) 1f else 0f, velaSpatialSlow(), PROGRESS_THRESHOLD, label = "stepDetail")
    BackHandler(enabled = detail != null, onBack = onClose)
    val showing = last.value ?: return
    if (detail == null && risen <= 0f) return
    TaskStepDetailSheet(detail = showing, onClose = onClose, risen = { risen })
}
