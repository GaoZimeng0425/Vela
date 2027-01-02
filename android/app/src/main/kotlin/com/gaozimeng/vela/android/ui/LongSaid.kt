package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 用户的话超过这么多行先收起 */
private const val SAID_LINES = 8

/** 气泡里用户的话:太长的先收起,底下一行「展开全文」。整条仍可由气泡下面的「复制」拿到 */
@Composable
internal fun LongSaid(
    text: String,
    selectable: Boolean,
) {
    var open by rememberSaveable(text) { mutableStateOf(false) }
    var long by remember(text) { mutableStateOf(false) }
    val said =
        @Composable {
            Text(
                text = text,
                style = VelaType.body,
                color = VelaColors.primary,
                maxLines = if (open) Int.MAX_VALUE else SAID_LINES,
                overflow = TextOverflow.Ellipsis,
                onTextLayout = { if (!open) long = it.hasVisualOverflow },
            )
        }
    Column(horizontalAlignment = Alignment.End) {
        if (selectable) SelectionContainer { said() } else said()
        if (long) {
            PressTarget(onClick = { open = !open }) {
                Text(
                    text = if (open) "收起" else "展开全文",
                    style = VelaType.label,
                    color = VelaColors.textSecondary,
                    modifier = Modifier.padding(top = DesignTokens.Spacing.sm.dp),
                )
            }
        }
    }
}
