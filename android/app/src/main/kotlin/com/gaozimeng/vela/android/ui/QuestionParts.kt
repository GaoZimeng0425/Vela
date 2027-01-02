package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.QuestionOption
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 一个选项行:单选是圆、多选是方框,选中的打勾;标签后跟「推荐」,下面一句说明。长的折行,整行可点 */
@Composable
internal fun QuestionOptionRow(
    option: QuestionOption,
    multiple: Boolean,
    picked: Boolean,
    recommended: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    PressTarget(
        onClick = onClick,
        enabled = enabled,
        modifier =
        Modifier.fillMaxWidth().semantics {
            role = if (multiple) Role.Checkbox else Role.RadioButton
            selected = picked
        },
    ) {
        val shape = RoundedCornerShape(DesignTokens.Radius.sm.dp)
        Row(
            Modifier
                .fillMaxWidth()
                .clip(shape)
                .background(if (picked) VelaColors.fillActive else VelaColors.fill)
                .padding(DesignTokens.Spacing.md.dp),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.md.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            PickMark(multiple, picked)
            Column(Modifier.weight(1f)) {
                Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                    Text(option.label.withVisibleMarks(), style = VelaType.body, color = VelaColors.primary, modifier = Modifier.weight(1f, fill = false))
                    if (recommended) Text("推荐", style = VelaType.caption, color = VelaColors.textSecondary)
                }
                if (option.note.isNotEmpty()) {
                    Text(option.note.withVisibleMarks(), style = VelaType.caption, color = VelaColors.textSecondary)
                }
            }
        }
    }
}

@Composable
private fun PickMark(
    multiple: Boolean,
    picked: Boolean,
) {
    val shape = if (multiple) RoundedCornerShape(DesignTokens.Radius.xs.dp) else CircleShape
    Box(
        Modifier
            .size(DesignTokens.Spacing.xl.dp)
            .clip(shape)
            .background(if (picked) VelaColors.greenTint else Color.Transparent)
            .border(Hairline, if (picked) VelaColors.green else VelaColors.textSecondary, shape),
        contentAlignment = Alignment.Center,
    ) {
        if (picked) {
            Icon(MaterialSymbols.Check, contentDescription = null, tint = VelaColors.green, modifier = Modifier.size(DesignTokens.Spacing.lg.dp))
        }
    }
}

/** 卡自己的输入行。单选与自由回答时键盘上是「发送」,直接交;多选时只收键盘,点「提交」一起交 */
@Composable
internal fun QuestionInput(
    field: TextFieldState,
    placeholder: String,
    multiple: Boolean,
    enabled: Boolean,
    onSend: () -> Unit,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.sm.dp)
    BasicTextField(
        state = field,
        enabled = enabled,
        textStyle = VelaType.body.copy(color = VelaColors.primary),
        cursorBrush = SolidColor(VelaColors.primary),
        lineLimits = TextFieldLineLimits.SingleLine,
        keyboardOptions = KeyboardOptions(imeAction = if (multiple) ImeAction.Done else ImeAction.Send),
        onKeyboardAction = { performDefault -> if (multiple) performDefault() else onSend() },
        modifier = Modifier.fillMaxWidth().semantics { contentDescription = placeholder },
        decorator = { inner ->
            Box(
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = TouchTarget)
                    .clip(shape)
                    .background(VelaColors.fill)
                    .border(Hairline, VelaColors.glassEdge, shape)
                    .padding(DesignTokens.Spacing.md.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (field.text.isEmpty()) Text(placeholder, style = VelaType.body, color = VelaColors.textSecondary)
                inner()
            }
        },
    )
}
