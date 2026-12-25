package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.Constraints
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 输入条里的输入框。[onTouch]:手指落在它上面(本来就有焦点时焦点不变,所以看的是手指) */
@Composable
internal fun ComposerField(
    value: TextFieldValue,
    onValueChange: (TextFieldValue) -> Unit,
    maxLines: Int,
    onTouch: () -> Unit,
    modifier: Modifier = Modifier,
) {
    BasicTextField(
        value = value,
        onValueChange = onValueChange,
        textStyle = VelaType.body.copy(color = VelaColors.primary),
        cursorBrush = SolidColor(VelaColors.primary),
        maxLines = maxLines,
        // 占位画在输入框里面:读屏念到的是同一个东西,点到占位也就是点到输入框
        decorationBox = { inner ->
            Box(contentAlignment = Alignment.CenterStart) {
                if (value.text.isEmpty()) {
                    Text(
                        text = COMPOSER_HINT,
                        style = VelaType.body,
                        color = VelaColors.textSecondary,
                        maxLines = 1,
                        modifier = Modifier.wholeOrNothing(),
                    )
                }
                inner()
            }
        },
        modifier =
        modifier
            .fillMaxWidth()
            .heightIn(min = TouchTarget)
            .pointerInput(Unit) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    onTouch()
                }
            },
    )
}

/** 放得下整句才画,放不下一个字都不出 */
private fun Modifier.wholeOrNothing(): Modifier =
    layout { measurable, constraints ->
        val whole = measurable.measure(constraints.copy(minWidth = 0, maxWidth = Constraints.Infinity))
        if (whole.width <= constraints.maxWidth) {
            layout(whole.width, whole.height) { whole.place(0, 0) }
        } else {
            layout(0, whole.height) {}
        }
    }

/** 输入框空着时的占位字 */
internal const val COMPOSER_HINT = "说点什么…"
