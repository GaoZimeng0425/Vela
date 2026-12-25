package com.gaozimeng.vela.android.ui.components

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.PRESSED_ALPHA
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.motion

/**
 * 能点的一块(DESIGN.md「Mobile (Android)」的「触控」「控件的状态」):
 * - 点得到的范围不小于 [TouchTarget];图形照刻度画在 [content] 里,不到 48dp 的(胶囊按钮、图标按钮)
 *   居中放着,外面自然多出一圈透明的触控区,图形本身不放大。
 * - 按下时整颗变淡(不透明度 [PRESSED_ALPHA]),带一档短淡入;不用 Material 的水波纹。
 * - 点不了的不响应按下。系统开了「移除动画」时 Compose 自己把淡入的时长归零。
 */
@Composable
fun PressTarget(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    /** 读屏念的「点两下……」后半句:光看里面的字猜不出点了去哪儿时给 */
    onClickLabel: String? = null,
    content: @Composable BoxScope.() -> Unit,
) {
    val interactions = remember { MutableInteractionSource() }
    val pressed by interactions.collectIsPressedAsState()
    val alpha by animateFloatAsState(
        targetValue = if (pressed) PRESSED_ALPHA else 1f,
        animationSpec = motion(DesignTokens.Motion.microInteraction),
        label = "pressAlpha",
    )
    Box(
        modifier
            .sizeIn(minWidth = TouchTarget, minHeight = TouchTarget)
            .graphicsLayer { this.alpha = alpha }
            .clickable(
                interactionSource = interactions,
                indication = null,
                enabled = enabled,
                onClickLabel = onClickLabel,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
        content = content,
    )
}
