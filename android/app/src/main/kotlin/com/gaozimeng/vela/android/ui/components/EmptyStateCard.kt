package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/**
 * 空白页(DESIGN.md「空白页」):整页、整张清单里什么都没有时,一张卡铺满内容区,
 * 正中上面一枚图标、下面一句这里会出现什么。离四边多远由用的地方经 [modifier] 留。与 Mac 的 `EmptyStateCard` 同一张方子。
 */
@Composable
internal fun EmptyStateCard(
    icon: ImageVector,
    text: String,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.lg.dp)
    Column(
        modifier
            .fillMaxSize()
            .clip(shape)
            .background(VelaColors.fill)
            .border(Hairline, VelaColors.glassEdge, shape)
            .padding(DesignTokens.Spacing.xxl.dp),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.md.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = VelaColors.textSecondary,
            modifier = Modifier.size(iconSize(DesignTokens.Typography.iconLg)),
        )
        Text(text = text, style = VelaType.body, color = VelaColors.textSecondary, textAlign = TextAlign.Center)
    }
}
