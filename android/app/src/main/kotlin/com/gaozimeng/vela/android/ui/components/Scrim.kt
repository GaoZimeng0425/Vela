package com.gaozimeng.vela.android.ui.components

import android.graphics.Shader
import android.os.Build
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.asComposeRenderEffect
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.GlassBlurRadius
import com.gaozimeng.vela.android.ui.theme.SCRIM_VEIL_ALPHA
import com.gaozimeng.vela.android.ui.theme.ScrimFade
import com.gaozimeng.vela.android.ui.theme.VelaColors
import kotlin.math.roundToInt

/**
 * 浮在滚动内容上的层的身后(DESIGN.md「Mobile (Android)」的「墨玻璃」第 1 条)。
 *
 * 这一条自己的范围里,身后的字不许透上来和它的字叠在一起(2026-12-25 用户真机截图):
 * - 没有系统模糊的(Android 11 及以下):铺实的底色;
 * - Android 12(API 31)起:把身后的内容真的糊开——列表先把每帧内容记进一个 [GraphicsLayer]
 *   (见 [recordForScrim]),这一层照自己所在的位置把对应的那一块画出来、外面包系统的 RenderEffect 模糊,
 *   上面再压一层底色([SCRIM_VEIL_ALPHA])。
 * 两种都只在朝着消息的外沿留 [ScrimFade] 高的一小段渐变,内容从这一段没进去。
 */
fun Modifier.recordForScrim(
    layer: GraphicsLayer?,
    enabled: Boolean,
): Modifier =
    if (enabled && layer != null) {
        drawWithContent {
            layer.record(IntSize(size.width.roundToInt(), size.height.roundToInt())) {
                this@drawWithContent.drawContent()
            }
            drawContent()
        }
    } else {
        this
    }

/**
 * 取层时整条录制层要往上挪多少:顶上的那条贴着屏幕顶,取层最上面这块,不用挪;底上的那条贴着屏幕底,取层最下面这块。
 * [boxHeight] 是画的时候量的,带小数;[layerHeight] 是整像素。
 */
internal fun scrimLayerOffsetY(
    fromTop: Boolean,
    layerHeight: Int,
    boxHeight: Float,
): Float = if (fromTop) 0f else -(layerHeight - boxHeight)

/** 整条实、外沿一小段淡出:[fromTop] 的外沿在下,否则在上 */
private fun DrawScope.scrimBrush(
    fromTop: Boolean,
    color: Color,
): Brush {
    val solid = if (size.height > 0f) (1f - ScrimFade.toPx() / size.height).coerceIn(0f, 1f) else 0f
    val clear = color.copy(alpha = 0f)
    return if (fromTop) {
        Brush.verticalGradient(0f to color, solid to color, 1f to clear)
    } else {
        Brush.verticalGradient(0f to clear, 1f - solid to color, 1f to color)
    }
}

/**
 * 一条浮层与它的身后:整条宽、贴着屏幕的一边(`fromTop = true` 贴顶,`false` 贴底——屏幕底,连键盘与导航栏
 * 让出的那一段都在里面,由 [content] 自己垫)。[content] 之外往消息那边多出 [ScrimFade] 高的渐变,
 * 这一段算在这一条的高度里:列表照它留白,停住时第一条、最后一条都不在渐变里。
 *
 * 实底那一段也接住点击(渐变那一段不接):身后的消息看不见,就不该点得中。
 *
 * 这里不裁 [content]:命令弹窗、换挡的小卡从输入条往上长,会伸到这一条的外面。
 */
@Composable
fun ScrimBack(
    layer: GraphicsLayer?,
    blurEnabled: Boolean,
    fromTop: Boolean,
    modifier: Modifier = Modifier,
    content: @Composable BoxScope.() -> Unit,
) {
    val blur = blurEnabled && layer != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
    Box(modifier) {
        if (blur) {
            Box(
                Modifier
                    .matchParentSize()
                    // 糊开的那一块也要在外沿淡出:单独成一层再按渐变抠
                    .graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
                    .clipToBounds()
                    .drawWithContent {
                        drawContent()
                        drawRect(scrimBrush(fromTop, Color.Black), blendMode = BlendMode.DstIn)
                    },
            ) {
                Box(
                    Modifier
                        .matchParentSize()
                        .graphicsLayer {
                            val radius = GlassBlurRadius.toPx()
                            renderEffect =
                                android.graphics.RenderEffect
                                    .createBlurEffect(radius, radius, Shader.TileMode.CLAMP)
                                    .asComposeRenderEffect()
                        }
                        .drawBehind {
                            translate(0f, scrimLayerOffsetY(fromTop, layer!!.size.height, size.height)) { drawLayer(layer) }
                        },
                )
            }
        }
        Box(
            Modifier
                .matchParentSize()
                .drawBehind { drawRect(scrimBrush(fromTop, VelaColors.backdrop.copy(alpha = if (blur) SCRIM_VEIL_ALPHA else 1f))) },
        )
        val solid = Modifier.padding(top = if (fromTop) 0.dp else ScrimFade, bottom = if (fromTop) ScrimFade else 0.dp)
        // 看不见的也点不中:实底把落在它上面的手指接住,不漏给身后的消息。渐变那一段还看得见底下,放过
        Box(Modifier.matchParentSize().then(solid).pointerInput(Unit) {})
        Box(solid, content = content)
    }
}
