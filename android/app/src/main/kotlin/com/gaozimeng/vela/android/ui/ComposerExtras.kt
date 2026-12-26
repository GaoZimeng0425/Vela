package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.focus.FocusManager
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChangedIgnoreConsumed
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.voice.DictationController

/**
 * 浮在输入条上方的那几张玻璃(命令弹窗、换挡小卡用的底),画法照 DESIGN.md「下拉单」,数值只从 DesignTokens 取。
 * 输入条本身在 Composer.kt。
 */

/** 权限档一档的字色:标准档不抢眼,离开了标准档就用颜色提醒(DESIGN.md「权限档选择器」) */
fun permissionTint(mode: PermissionMode): Color =
    when (mode) {
        PermissionMode.PERMISSION_MODE_AUTO_APPROVE -> VelaColors.orange
        PermissionMode.PERMISSION_MODE_READ_ONLY -> VelaColors.blue
        else -> VelaColors.primary
    }

/** 下拉单的底(与输入卡片同一张玻璃:圆角 md、白阶、细边、顶边受光——DESIGN.md「下拉单」)。它直接浮在消息上,底先铺一层页面底色:上面是要读的字 */
@Composable
internal fun SheetPanel(
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    Box(
        modifier
            .fillMaxWidth()
            .clip(shape)
            .background(VelaColors.backdrop)
            .background(VelaColors.fill)
            .drawBehind {
                val inset = HighlightInset.toPx()
                drawLine(
                    color = VelaColors.glassHighlight,
                    start = Offset(inset, Hairline.toPx() / 2),
                    end = Offset(size.width - inset, Hairline.toPx() / 2),
                    strokeWidth = Hairline.toPx(),
                )
            }
            .border(Hairline, VelaColors.glassEdge, shape)
            .padding(vertical = DesignTokens.Spacing.xs.dp),
    ) {
        Column {
            content()
        }
    }
}

/**
 * 点这一块就退出编辑(键盘收起、输入框失焦,在听写就停下、听到的留着):对话页把它给消息列表,照参照的做法——点内容区收起 Composer,
 * 点顶栏不收。输入条与放行卡浮在列表前面,点它们轮不到这一条。
 * 只有「点」算:手指挪出过触控死区、或被滚动拿走了,是在翻列表;按久了是在选字,都不动。不吞事件:内容区里可点的行照常响应。
 */
internal fun Modifier.endEditingOnTap(
    focusManager: FocusManager,
    dictation: DictationController,
): Modifier =
    pointerInput(focusManager, dictation) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            while (true) {
                // 主通道里子项先看过这个事件:滚动把位移拿走了,这里就看得见
                val event = awaitPointerEvent(PointerEventPass.Main)
                val change = event.changes.firstOrNull { it.id == down.id } ?: return@awaitEachGesture
                val dragged = (change.position - down.position).getDistance() > viewConfiguration.touchSlop
                if (dragged || (change.isConsumed && change.positionChangedIgnoreConsumed())) return@awaitEachGesture
                if (!change.pressed) {
                    // 长按是在选字复制,松手不算点:清焦点会把刚选上的连菜单一起收掉
                    if (change.uptimeMillis - down.uptimeMillis >= viewConfiguration.longPressTimeoutMillis) return@awaitEachGesture
                    break
                }
            }
            dictation.stop()
            focusManager.clearFocus()
        }
    }
