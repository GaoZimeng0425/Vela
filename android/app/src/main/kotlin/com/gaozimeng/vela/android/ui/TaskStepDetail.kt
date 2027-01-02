package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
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
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.tasks.TaskStepDetail
import com.gaozimeng.vela.android.tasks.stepUsageLine
import com.gaozimeng.vela.android.ui.components.DragSheet
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.components.SheetState
import com.gaozimeng.vela.android.ui.components.Skeleton
import com.gaozimeng.vela.android.ui.components.SkeletonLines
import com.gaozimeng.vela.android.ui.components.rememberSheetState
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 步全文的底部弹层:与「现在」面板同一个壳([DragSheet]),能拖、身后压暗;
 * 全文可以选,下面一行那一步的用量(没报不出)。拖下去、点身后、右上角或返回键收掉。
 */
@Composable
internal fun TaskStepDetailSheet(
    detail: TaskStepDetail,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    open: Boolean = true,
    state: SheetState = rememberSheetState(open),
) {
    DragSheet(
        state = state,
        open = open,
        // 收掉就没有内容了,叫不回来
        onOpen = null,
        onClose = onClose,
        // 盖不盖着由调用方定:被盖住时 [open] 是假
        onTop = true,
        heightFraction = HEIGHT_FRACTION,
        grabTag = "step-grab",
        panelTag = "step-panel",
        header = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(text = "这一步的全文", style = VelaType.bodyStrong, color = VelaColors.primary, modifier = Modifier.weight(1f))
                IconAction(icon = MaterialSymbols.Close, contentDescription = "收起", onClick = onClose)
            }
        },
        modifier = modifier,
    ) {
        Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
        if (detail.loading) {
            Skeleton(label = "正在读这一步的记录") { SkeletonLines(listOf(0.dp, 60.dp, 24.dp)) }
        } else {
            // 铺满宽:短行右边的空白也算在全文里,拖那儿同样先滚字
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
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

/** 步全文的开合:[detail] 来了升起,收了落下去再撤(落的时候留着最后的样子) */
@Composable
internal fun TaskStepDetailHost(
    detail: TaskStepDetail?,
    onClose: () -> Unit,
) {
    val last = remember { mutableStateOf(detail) }
    if (detail != null) last.value = detail
    val state = rememberSheetState(detail != null)
    val showing = last.value ?: return
    TaskStepDetailSheet(detail = showing, onClose = onClose, open = detail != null, state = state)
}

/** 步全文的面板占屏幕这么高 */
private const val HEIGHT_FRACTION = 0.7f
