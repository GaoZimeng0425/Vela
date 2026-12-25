package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 命令块与代码块(DESIGN.md 的 `components.code-block`):等宽的字、圆角 md、一层可点的白阶。
 * 放行卡、任务卡上的放行条里要人看一眼的那条命令,回复正文里的围栏代码块,都是这一块。
 * [visibleLines] 给了就封顶:最多露出这么多行,再长的在块里上下滚(放行卡用,长命令不把按钮顶出屏幕);
 * 下面还有字时,块底的留白里露出半行,看得出能往下滚。
 */
@Composable
fun CodeBlock(
    text: String,
    modifier: Modifier = Modifier,
    visibleLines: Int = Int.MAX_VALUE,
) {
    val capped =
        if (visibleLines == Int.MAX_VALUE) {
            Modifier
        } else {
            val measurer = rememberTextMeasurer()
            val density = LocalDensity.current
            val lines =
                remember(measurer, density, visibleLines) {
                    val height = measurer.measure("一\n".repeat(visibleLines - 1) + "一", VelaType.mono).size.height
                    with(density) { height.toDp() }
                }
            Modifier
                .heightIn(max = lines + DesignTokens.Spacing.md.dp * 2)
                // 换了一条命令从头看起
                .verticalScroll(key(text) { rememberScrollState() })
        }
    Text(
        text = text,
        style = VelaType.mono,
        color = VelaColors.primary,
        modifier =
        modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(DesignTokens.Radius.md.dp))
            .background(VelaColors.fillHover)
            .then(capped)
            .padding(DesignTokens.Spacing.md.dp),
    )
}
