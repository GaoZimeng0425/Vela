package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.LinearGradientShader
import androidx.compose.ui.graphics.Shader
import androidx.compose.ui.graphics.ShaderBrush
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import com.gaozimeng.vela.android.ui.theme.GlassBlurRadius
import com.gaozimeng.vela.android.ui.theme.SCRIM_VEIL_ALPHA
import com.gaozimeng.vela.android.ui.theme.ScrimFade
import com.gaozimeng.vela.android.ui.theme.VelaColors
import dev.chrisbanes.haze.HazeState
import dev.chrisbanes.haze.HazeStyle
import dev.chrisbanes.haze.HazeTint
import dev.chrisbanes.haze.hazeEffect

/**
 * 浮层身后那份滚动内容。只在浮层外面给:内容自己(hazeSource 里面)拿到它会变成糊自己。
 * 没给的地方(别的页、单独摆零件)浮层照旧铺实底。
 */
val LocalFrost = compositionLocalOf<HazeState?> { null }

/** 毛玻璃:把 [LocalFrost] 那份内容糊开垫在身后(DESIGN.md「Mobile (Android)」的「墨玻璃」第 1 条)。没给内容时什么都不做 */
@Composable
fun Modifier.frosted(mask: Brush? = null): Modifier {
    val state = LocalFrost.current ?: return this
    val style =
        HazeStyle(
            backgroundColor = VelaColors.backdrop,
            tints = listOf(HazeTint(VelaColors.backdrop.copy(alpha = SCRIM_VEIL_ALPHA)), HazeTint(VelaColors.fill)),
            blurRadius = GlassBlurRadius,
            noiseFactor = 0f,
        )
    return hazeEffect(state, style) {
        // Android 11 及以下默认只盖一层半透明底,开了才用 RenderScript 真模糊
        blurEnabled = true
        this.mask = mask
    }
}

/**
 * 顶栏与它的身后:整条宽、贴着屏幕顶。[content] 之外往下多出 [ScrimFade] 高的渐隐。
 * 渐隐以上接住点击(身后的消息看不清,就不该点得中),渐隐那一段放过。
 */
@Composable
fun ScrimBack(
    modifier: Modifier = Modifier,
    content: @Composable BoxScope.() -> Unit,
) {
    val fade = with(LocalDensity.current) { ScrimFade.toPx() }
    val back =
        if (LocalFrost.current == null) {
            Modifier.background(VelaColors.backdrop)
        } else {
            Modifier.frosted(BottomFade(fade))
        }
    val solid = Modifier.padding(bottom = ScrimFade)
    Box(modifier) {
        Box(Modifier.matchParentSize().then(back))
        Box(Modifier.matchParentSize().then(solid).pointerInput(Unit) {})
        Box(solid, content = content)
    }
}

/** 蒙版:整块不透明,最下面 [height] 像素渐变到透明 */
private data class BottomFade(
    val height: Float,
) : ShaderBrush() {
    override fun createShader(size: Size): Shader =
        LinearGradientShader(
            from = Offset(0f, size.height - height),
            to = Offset(0f, size.height),
            colors = listOf(Color.Black, Color.Transparent),
        )
}
