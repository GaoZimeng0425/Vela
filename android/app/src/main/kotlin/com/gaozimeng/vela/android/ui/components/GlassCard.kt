package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.VelaColors

/**
 * 玻璃上的一张卡:一层白阶、一圈细边、卡顶一道受光(DESIGN.md「Elevation & Depth」的「边与光」,
 * 与 Mac 的 GlassStyle 是同一张方子)。受光是卡顶上 1dp 高的一条线,两头各让开 [HighlightInset]。
 *
 * 这一层不糊身后:第 3 步的页面都不滚动,卡底下没有东西。浮在滚动内容上的层(顶栏、面板)怎么糊,
 * 留给有滚动内容的那一步(DESIGN.md「Mobile (Android)」的「墨玻璃」第 1 条)。
 */
@Composable
fun GlassCard(
    modifier: Modifier = Modifier,
    fill: Color = VelaColors.fill,
    content: @Composable ColumnScope.() -> Unit,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    val edge = VelaColors.glassEdge
    val highlight = VelaColors.glassHighlight
    Column(
        modifier
            .clip(shape)
            .background(fill)
            .drawBehind {
                val inset = HighlightInset.toPx()
                val thickness = Hairline.toPx()
                drawLine(
                    color = highlight,
                    start = Offset(inset, thickness / 2),
                    end = Offset(size.width - inset, thickness / 2),
                    strokeWidth = thickness,
                )
            }
            .border(Hairline, edge, shape)
            .padding(DesignTokens.Spacing.lg.dp),
        content = content,
    )
}
