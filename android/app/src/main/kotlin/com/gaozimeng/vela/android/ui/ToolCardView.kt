package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.ToolCard
import com.gaozimeng.vela.android.proto.ToolCardRow
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.RowArrow
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 先露几行,多的点一下在原处展开(同 Mac) */
private const val FOLDED_ROWS = 5

/**
 * 消息列表里的一张工具卡(ADR-0069、ADR-0070 第 14 条;docs/design/chat-window.md「工具卡」):标题、几行、行上的按钮。
 * 合并、按钮给不给、点没点过都由 Mac 算好。点按钮等于用户说那句话([onSay]);null = 没连着,按钮点不了
 */
@Composable
internal fun ToolCardView(
    card: ToolCard,
    onSay: ((String) -> Unit)?,
    modifier: Modifier = Modifier,
) {
    var showsAll by rememberSaveable { mutableStateOf(false) }
    // 刚点过的先变灰,不等 Mac 那边回来:连点两下、滚出屏幕再滚回来都只说一句
    var tapped by rememberSaveable { mutableStateOf(emptyList<String>()) }
    val folded = !showsAll && card.rowsCount > FOLDED_ROWS
    GlassCard(modifier.fillMaxWidth()) {
        Column(verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            Text(card.title, style = VelaType.bodyStrong, color = VelaColors.primary)
            (if (folded) card.rowsList.take(FOLDED_ROWS) else card.rowsList).forEach { row ->
                CardRow(
                    row = row,
                    enabled = onSay != null && !row.button.used && row.button.say !in tapped,
                    onTap = {
                        tapped = tapped + row.button.say
                        onSay?.invoke(row.button.say)
                    },
                )
            }
            if (folded) {
                Row(
                    Modifier.fillMaxWidth().clickable { showsAll = true }.heightIn(min = TouchTarget),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "还有 ${card.rowsCount + card.dropped - FOLDED_ROWS} 件",
                        style = VelaType.caption,
                        color = VelaColors.textSecondary,
                    )
                    RowArrow()
                }
            } else if (card.dropped > 0) {
                Text("另有 ${card.dropped} 件没列出", style = VelaType.caption, color = VelaColors.textSecondary)
            }
        }
    }
}

/** 一行:行首、正文与次要文字、按钮 */
@Composable
private fun CardRow(
    row: ToolCardRow,
    enabled: Boolean,
    onTap: () -> Unit,
) {
    Row(
        Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (row.lead.isNotEmpty()) Text(row.lead, style = VelaType.caption, color = VelaColors.textSecondary)
        Column(Modifier.weight(1f)) {
            Text(row.text, style = VelaType.body, color = VelaColors.primary)
            if (row.note.isNotEmpty()) Text(row.note, style = VelaType.caption, color = VelaColors.textSecondary)
        }
        if (row.hasButton()) {
            CapsuleButton(
                text = row.button.title,
                onClick = onTap,
                enabled = enabled,
                // 读屏念得出是哪一件
                modifier = Modifier.semantics { contentDescription = "${row.button.title}:${row.text}" },
            )
        }
    }
}
