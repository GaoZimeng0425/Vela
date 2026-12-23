package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 命令块与代码块(DESIGN.md 的 `components.code-block`):等宽的字、圆角 md、一层可点的白阶。
 * 放行卡、任务卡上的放行条里要人看一眼的那条命令,回复正文里的围栏代码块,都是这一块。
 */
@Composable
fun CodeBlock(
    text: String,
    modifier: Modifier = Modifier,
) {
    Text(
        text = text,
        style = VelaType.mono,
        color = VelaColors.primary,
        modifier =
        modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(DesignTokens.Radius.md.dp))
            .background(VelaColors.fillHover)
            .padding(DesignTokens.Spacing.md.dp),
    )
}
