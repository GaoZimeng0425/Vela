package com.gaozimeng.vela.android.ui.components

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import kotlinx.coroutines.delay

/**
 * 骨架屏(DESIGN.md「骨架屏」):内容还在取时,先摆出它大概的样子,一道亮从左扫到右。
 * [content] 里摆 [SkeletonLine]、[SkeletonLines]、[SkeletonBlock];读屏只念 [label]。
 * 系统开了「移除动画」时扫光直接停在右边界外,只剩静态的形状。
 */
@Composable
internal fun Skeleton(
    label: String,
    modifier: Modifier = Modifier,
    spacing: Dp = 0.dp,
    content: @Composable ColumnScope.() -> Unit,
) {
    var shown by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        delay(SKELETON_DELAY_MS)
        shown = true
    }
    val sweep by rememberInfiniteTransition(label = "skeleton").animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(tween(SWEEP_MS, easing = LinearEasing)),
        label = "sweep",
    )
    val light = VelaColors.fillActive
    Column(
        modifier
            // 单独一层:扫过去的亮只落在形状上(SrcAtop)
            .graphicsLayer {
                alpha = if (shown) 1f else 0f
                compositingStrategy = CompositingStrategy.Offscreen
            }
            .drawWithContent {
                drawContent()
                val center = (sweep * 2 - 0.5f) * size.width
                drawRect(
                    brush = Brush.horizontalGradient(
                        listOf(Color.Transparent, light, Color.Transparent),
                        startX = center - size.width / 2,
                        endX = center + size.width / 2,
                    ),
                    blendMode = BlendMode.SrcAtop,
                )
            }
            .clearAndSetSemantics { contentDescription = label },
        verticalArrangement = Arrangement.spacedBy(spacing),
        content = content,
    )
}

/** 代替一行字的一条;不给宽就占满 */
@Composable
internal fun SkeletonLine(
    modifier: Modifier = Modifier,
    width: Dp? = null,
) {
    Box(modifier.height(LineHeight), contentAlignment = Alignment.CenterStart) {
        Box(
            (if (width == null) Modifier.fillMaxWidth() else Modifier.width(width))
                .height(BarHeight)
                .background(VelaColors.fillHover, RoundedCornerShape(DesignTokens.Radius.xs.dp)),
        )
    }
}

/** 代替一段字的几条。[trailing] 是每条右边空出多少:参差一点才像字 */
@Composable
internal fun SkeletonLines(trailing: List<Dp>) {
    Column(verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp)) {
        trailing.forEach { SkeletonLine(Modifier.fillMaxWidth().padding(end = it)) }
    }
}

/** 代替一张卡或一个气泡的一整块,圆角给要出来的那个东西的圆角;宽由 [modifier] 定 */
@Composable
internal fun SkeletonBlock(
    height: Dp,
    radius: Float,
    modifier: Modifier = Modifier,
) {
    Box(modifier.height(height).background(VelaColors.fillHover, RoundedCornerShape(radius.dp)))
}

/** 等这么久还没取到才出:一下就好的不闪一下 */
private const val SKELETON_DELAY_MS = 200L

/** 扫一遍多久,与 Mac 同 */
private const val SWEEP_MS = 1600

private val BarHeight = 10.dp
private val LineHeight = 16.dp
