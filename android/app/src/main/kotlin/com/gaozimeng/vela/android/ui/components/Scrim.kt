package com.gaozimeng.vela.android.ui.components

import android.graphics.Shader
import android.os.Build
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.asComposeRenderEffect
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.unit.IntSize
import com.gaozimeng.vela.android.ui.theme.GlassBlurRadius
import com.gaozimeng.vela.android.ui.theme.VelaColors
import kotlin.math.roundToInt

/**
 * 浮在滚动内容上的层的身后(DESIGN.md「Mobile (Android)」的「墨玻璃」第 1 条):
 * Android 12(API 31)起把身后的内容真的糊开——列表先把每帧内容记进一个 [GraphicsLayer]
 * (见 [recordForScrim]),这一层照自己所在的位置把对应的那一块画出来,外面包系统的
 * RenderEffect 模糊;更早的系统没有模糊,退成「从透明到底色 backdrop 的短渐变」做过渡,
 * 叠色、边与光照旧,只是不糊。渐变的高度、模糊的半径在 `VelaTheme.kt` 的常量里。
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
 * 一条浮层的身后:整条宽、贴着屏幕的一条。API 31+ 且 [blurEnabled](底下确实有内容)时,
 * 从 [layer] 里画出自己这块(整条在屏幕顶上取 `fromTop = true`,在底上取 `false`),糊开;
 * 否则画 [fromTop] 定向的短渐变。模糊只糊「身后」那一块:它是单独的一层,[content]
 * (浮层自己的叠色、边与光)画在它上面,不参与模糊。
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
    Box(modifier.clipToBounds()) {
        if (blur) {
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
                        // 这一条贴着屏幕边:顶上的取层最上面这块,底下的取最下面这块
                        val dy = if (fromTop) 0f else -layer!!.size.height + size.height
                        translate(0f, dy) { drawLayer(layer) }
                    },
            )
        } else {
            // 没有模糊的那一档:从透明到底色的短渐变
            Box(
                Modifier
                    .matchParentSize()
                    .drawBehind {
                        val brush =
                            if (fromTop) {
                                Brush.verticalGradient(listOf(VelaColors.backdrop, VelaColors.backdrop.copy(alpha = 0f)))
                            } else {
                                Brush.verticalGradient(listOf(VelaColors.backdrop.copy(alpha = 0f), VelaColors.backdrop))
                            }
                        drawRect(brush)
                    },
            )
        }
        content()
    }
}
