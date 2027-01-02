package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.markdown.COPIED_MS
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.PRESSED_ALPHA
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import kotlinx.coroutines.delay

/**
 * 消息的操作行(DESIGN.md `components.input-mark`):左边写时间,右边一枚「复制」。
 * 行高照按钮的 48dp 触控区(DESIGN.md「Mobile (Android)」的「触控」),整行高度恒定、不参与任何动效:
 * 流式回复一段段长高时它不动,不添乱。
 */
@Composable
internal fun Footnote(
    text: String,
    /** 点「复制」交给上面的那段话;还在写(草稿)时是 null:按钮禁用、变淡,点了没反应 */
    copy: String?,
    onCopy: (String) -> Unit,
) {
    Row(
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        // 字多了(时间接用量)折行也让出「复制」的位置,不把它挤出屏外
        if (text.isNotEmpty()) {
            Text(
                text = text,
                style = VelaType.caption,
                color = VelaColors.textSecondary,
                modifier = Modifier.weight(1f, fill = false),
            )
        }
        // 复制看不出变化:原处图标换成对勾,一会儿换回(DESIGN.md「Interaction」的「做完之后」)
        var copied by remember(copy) { mutableStateOf(false) }
        LaunchedEffect(copied) {
            if (!copied) return@LaunchedEffect
            delay(COPIED_MS)
            copied = false
        }
        PressTarget(
            onClick = {
                copy?.let {
                    onCopy(it)
                    copied = true
                }
            },
            enabled = copy != null,
            // 禁用的照圆按钮的惯例整枚变淡(ComposerCircleButton)
            modifier =
            Modifier
                .alpha(if (copy != null) 1f else PRESSED_ALPHA / 2)
                .testTag("feed-copy"),
            onClickLabel = "复制这条消息",
        ) {
            Icon(
                imageVector = if (copied) MaterialSymbols.Check else MaterialSymbols.ContentCopy,
                contentDescription = if (copied) "已复制" else "复制",
                tint = VelaColors.textSecondary,
                // 换成对勾时读屏念一次
                modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)).semantics { liveRegion = LiveRegionMode.Polite },
            )
        }
    }
}

/** 标记、来源、时间这几样接成一行,用「·」隔开,没有的不占位 */
internal fun footnoteLine(vararg parts: String?): String = parts.filterNot { it.isNullOrBlank() }.joinToString(" · ")
