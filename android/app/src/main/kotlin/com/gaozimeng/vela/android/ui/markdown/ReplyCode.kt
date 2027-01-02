package com.gaozimeng.vela.android.ui.markdown

import android.content.ClipData
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.DisableSelection
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.toClipEntry
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** 回复里的代码块:与命令块同一种底(DESIGN.md `components.code-block`),多一行语言名与「复制」 */
@Composable
internal fun ReplyCode(
    code: String,
    language: String,
) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var copied by remember(code) { mutableStateOf(false) }
    LaunchedEffect(copied) {
        if (!copied) return@LaunchedEffect
        delay(COPIED_MS)
        copied = false
    }
    Column(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(DesignTokens.Radius.md.dp))
            .background(VelaColors.fillHover),
    ) {
        DisableSelection {
            Row(Modifier.padding(start = DesignTokens.Spacing.md.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(text = language, style = VelaType.caption, color = VelaColors.textSecondary, modifier = Modifier.weight(1f))
                PressTarget(
                    onClick = {
                        scope.launch { clipboard.setClipEntry(ClipData.newPlainText("代码", code).toClipEntry()) }
                        copied = true
                    },
                ) {
                    Text(text = if (copied) "已复制" else "复制", style = VelaType.label, color = VelaColors.textSecondary)
                }
            }
        }
        Text(
            text = code,
            style = VelaType.mono,
            color = VelaColors.primary,
            modifier =
            Modifier.padding(start = DesignTokens.Spacing.md.dp, end = DesignTokens.Spacing.md.dp, bottom = DesignTokens.Spacing.md.dp),
        )
    }
}

/** 「已复制」停多久变回来 */
internal const val COPIED_MS = 2_000L
