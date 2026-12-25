package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.VelaColors

/**
 * 从屏幕底升起的一块面板(一步的全文、对话页以外的页上的放行卡):纯黑不透的底——上面全是要读的字,
 * 身后的页不能透上来;上面两角圆角 lg、一圈细边、顶边受光,与 [GlassCard] 同一张方子。
 * [risen] 是升起来了多少(0 = 整块在屏幕底下,1 = 到位),只在画的时候读,走动时不重新排版。
 */
@Composable
fun BottomPanel(
    modifier: Modifier = Modifier,
    risen: () -> Float = { 1f },
    content: @Composable ColumnScope.() -> Unit,
) {
    val shape = RoundedCornerShape(topStart = DesignTokens.Radius.lg.dp, topEnd = DesignTokens.Radius.lg.dp)
    Column(
        modifier
            .fillMaxWidth()
            .graphicsLayer { translationY = (1f - risen().coerceIn(0f, 1f)) * size.height }
            .clip(shape)
            .background(VelaColors.backdrop)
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
            .padding(DesignTokens.Spacing.lg.dp)
            .navigationBarsPadding(),
        content = content,
    )
}
