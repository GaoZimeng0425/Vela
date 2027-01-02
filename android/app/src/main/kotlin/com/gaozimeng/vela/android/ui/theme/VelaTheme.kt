package com.gaozimeng.vela.android.ui.theme

import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.SpringSpec
import androidx.compose.animation.core.TweenSpec
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.LocalRippleConfiguration
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * Vela 的 Compose 主题:在生成的 [DesignTokens] 外面包一层(DESIGN.md「Mobile (Android)」)。
 *
 * 颜色、字号、圆角、间距、动效只有 [DesignTokens] 一个出处,这里不写死数值,只把令牌翻成 Compose 的类型。
 * 规范正文里写的几个数(按下的不透明度、状态点的大小、细边的宽度、48dp 的点击区)在 [PRESSED_ALPHA]、
 * [StatusDotSize]、[Hairline] 与 [TouchTarget] 里定成常量。
 *
 * 界面代码用 [VelaColors]、[VelaType]、[iconSize] 与 `DesignTokens.Radius` / `DesignTokens.Spacing` / `DesignTokens.Motion`,
 * 不用 Material 的语义样式(DESIGN.md「Typography」)。图标大小用 [iconSize],读作 dp、不跟系统字体缩放。
 */

/** [DesignTokens.Colors] 翻成 Compose 的颜色 */
object VelaColors {
    val primary = Color(DesignTokens.Colors.primary)
    val textSecondary = Color(DesignTokens.Colors.textSecondary)
    val textTertiary = Color(DesignTokens.Colors.textTertiary)

    /** 白阶:静止的一层 */
    val fill = Color(DesignTokens.Colors.fill)

    /** 白阶:可点或次一级的一层 */
    val fillHover = Color(DesignTokens.Colors.fillHover)

    /** 白阶:要突出的一层 */
    val fillActive = Color(DesignTokens.Colors.fillActive)

    /** 白阶:只给当前最重要的操作 */
    val fillEmphasis = Color(DesignTokens.Colors.fillEmphasis)

    val amber = Color(DesignTokens.Colors.amber)
    val green = Color(DesignTokens.Colors.green)
    val red = Color(DesignTokens.Colors.red)
    val recording = Color(DesignTokens.Colors.recording)
    val orange = Color(DesignTokens.Colors.orange)
    val blue = Color(DesignTokens.Colors.blue)

    /** 有色的胶囊:底是与字同色的淡色 */
    val amberTint = Color(DesignTokens.Colors.amberTint)
    val greenTint = Color(DesignTokens.Colors.greenTint)
    val blueTint = Color(DesignTokens.Colors.blueTint)
    val redTint = Color(DesignTokens.Colors.redTint)

    /** 玻璃四周那一圈细边 */
    val glassEdge = Color(DesignTokens.Colors.Glass.edge)

    /** 玻璃卡顶内缩处那一道受光 */
    val glassHighlight = Color(DesignTokens.Colors.Glass.highlight)

    /** 玻璃面身后的底色:手机上是纯黑 */
    val backdrop = Color(DesignTokens.Colors.backdrop)
}

private fun DesignTokens.FontSpec.toTextStyle() = TextStyle(
    fontFamily = if (monospace) FontFamily.Monospace else FontFamily.SansSerif,
    fontSize = size.sp,
    fontWeight = FontWeight(weight),
)

/**
 * 八档文字:与 Mac 同名、同用途,数值是手机自己的档(DESIGN.md `typography.mobile-*`)。
 * 读作 sp,跟着系统的字体大小缩放。
 */
object VelaType {
    /** 标记、箭头。不该被读成正文 */
    val caption = DesignTokens.Typography.caption.toTextStyle()

    /** 徽标、胶囊、按钮上的字 */
    val label = DesignTokens.Typography.label.toTextStyle()

    /** 工具调用那一行、类型、步骤全文 */
    val monoCaption = DesignTokens.Typography.monoCaption.toTextStyle()

    /** 命令块、代码块 */
    val mono = DesignTokens.Typography.mono.toTextStyle()

    /** 正文、说明、问话、空列表的提示 */
    val body = DesignTokens.Typography.body.toTextStyle()

    /** 面板标题 */
    val bodyStrong = DesignTokens.Typography.bodyStrong.toTextStyle()

    /** 要人一眼看到的那一句 */
    val lead = DesignTokens.Typography.lead.toTextStyle()

    /** 标题 */
    val title = DesignTokens.Typography.title.toTextStyle()
}

/** 一档图标的大小(dp):四档之一,不跟系统字体缩放 */
fun iconSize(tier: DesignTokens.FontSpec): Dp = tier.size.dp

/** 一档动效翻成 Compose 的补间:时长与缓动都取自令牌 */
fun <T> motion(spec: DesignTokens.MotionSpec): TweenSpec<T> = tween(
    durationMillis = spec.durationMillis,
    easing = CubicBezierEasing(spec.x1, spec.y1, spec.x2, spec.y2),
)

/**
 * 手机上位移、变形、显隐用的弹簧(docs/research/mobile-prd.md 第 6 节,曲线取自 Material 3 的 Standard 一套):
 * 不设固定时长,走到一半再碰就从当下的位置与速度接着走。系统关了动画时 Compose 自己让它们直接到位。
 * 颜色、按下变淡这类小反馈照旧用 [motion]。
 */

/** 快速位移:按钮、徽标、提示、箭头 */
fun <T> velaSpatialFast(): SpringSpec<T> = spring(dampingRatio = SPATIAL_DAMPING, stiffness = 1400f)

/** 默认位移:气泡、条、卡片、输入条变形、展开收起 */
fun <T> velaSpatial(): SpringSpec<T> = spring(dampingRatio = SPATIAL_DAMPING, stiffness = 700f)

/** 慢速位移:面板、整页。[visibilityThreshold]:差多少算到位,拿 0 到 1 的进度去移一整屏时给 [PROGRESS_THRESHOLD] */
fun <T> velaSpatialSlow(visibilityThreshold: T? = null): SpringSpec<T> =
    spring(dampingRatio = SPATIAL_DAMPING, stiffness = 300f, visibilityThreshold = visibilityThreshold)

/** 显隐:透明度 */
fun <T> velaEffects(): SpringSpec<T> = spring(dampingRatio = 1f, stiffness = 1600f)

/** 位移弹簧的阻尼:几乎不回弹 */
private const val SPATIAL_DAMPING = 0.9f

/** 进度从 0 走到 1 移的是一整屏:差不到半个像素才算到位(默认的 0.01 在满屏宽上是十来个像素,收尾会跳一下) */
const val PROGRESS_THRESHOLD = 0.0004f

/** 点得到的范围不小于这个数(DESIGN.md「Mobile (Android)」的「触控」;Android 的无障碍准则) */
val TouchTarget: Dp = 48.dp

/** 按下时整颗变淡的不透明度(DESIGN.md「控件的状态」) */
const val PRESSED_ALPHA = 0.65f

/** 状态点这一粒圆的大小(DESIGN.md「状态点」;1pt 在手机上读作 1dp) */
val StatusDotSize: Dp = 7.dp

/**
 * 对话页左边缘用户消息指示条的触摸带宽(ui/MessageRail.kt);画着的短横线最长到 16dp,消息从 [FeedStartInset] 起,
 * 中间空出 8dp。带一直接到气泡里的字跟前,盖住的只是气泡的左内边:再窄手指落不准,真机上会变成滚列表。
 * 不在气泡里的行(组头、来源标签、工具行的图标)最左 12dp 点了算指示条的(只在带那么高的范围内)。
 */
val RailBandWidth: Dp = 36.dp

/** 触摸带在第一条上面、最后一条下面各多接的一截:话少时整列只有几十 dp 高,手指落不准 */
val RailReach: Dp = DesignTokens.Spacing.xxl.dp

/** 消息列表的左留白:比右边多 8dp,让开指示条 */
val FeedStartInset: Dp = DesignTokens.Spacing.xxl.dp

/** 指示条短横线的粗细;长短与间距取间距刻度 */
val RailBarThickness: Dp = 2.dp

/** 细边与受光那一道的宽度(DESIGN.md「Elevation & Depth」;1pt 在手机上读作 1dp) */
val Hairline: Dp = 1.dp

/** 卡顶受光那一条线两头各让开的距离:与 Mac 的 GlassStyle.highlightInset 同值,两处手抄互认 */
val HighlightInset: Dp = 10.dp

/**
 * 浮在内容上的层(对话页的顶栏、输入条)身后真模糊的半径(API 31+ 才生效):
 * DESIGN.md 没给手机的模糊半径档,参照 Mac 的 `.ultraThinMaterial` 的观感取 20dp 一档;
 * 真机看过再调(截图基线是 Robolectric 画的,画不出 RenderEffect 的真实效果)。
 */
val GlassBlurRadius: Dp = 20.dp

/**
 * 浮层外沿的那一小段渐变:浮层自己的身后是实的(有模糊的系统上是模糊上再压一层),
 * 只在朝着消息的那一边留这么高的过渡,内容在这一段里没进去。取间距刻度最大的一档。
 */
val ScrimFade: Dp = DesignTokens.Spacing.xxl.dp

/** 有模糊的系统上,糊开的内容上面再压多实的一层底色:糊开的字仍有明暗,不压的话标题与占位字读着费劲 */
const val SCRIM_VEIL_ALPHA = 0.96f

private val VelaColorScheme: ColorScheme = darkColorScheme(
    primary = VelaColors.primary,
    onPrimary = VelaColors.backdrop,
    secondary = VelaColors.textSecondary,
    onSecondary = VelaColors.primary,
    background = VelaColors.backdrop,
    onBackground = VelaColors.primary,
    surface = VelaColors.backdrop,
    onSurface = VelaColors.primary,
    surfaceVariant = VelaColors.fill,
    onSurfaceVariant = VelaColors.textSecondary,
    outline = VelaColors.glassEdge,
    error = VelaColors.red,
    onError = VelaColors.primary,
)

private val VelaShapes = Shapes(
    small = RoundedCornerShape(DesignTokens.Radius.sm.dp),
    medium = RoundedCornerShape(DesignTokens.Radius.md.dp),
    large = RoundedCornerShape(DesignTokens.Radius.lg.dp),
    extraLarge = RoundedCornerShape(DesignTokens.Radius.xl.dp),
)

/** Material 自己的语义样式也指到八档上:Material 组件里冒出来的字不会落到系统默认的字号 */
private val MaterialType = Typography(
    displayLarge = VelaType.title,
    displayMedium = VelaType.title,
    displaySmall = VelaType.title,
    headlineLarge = VelaType.title,
    headlineMedium = VelaType.title,
    headlineSmall = VelaType.bodyStrong,
    titleLarge = VelaType.title,
    titleMedium = VelaType.bodyStrong,
    titleSmall = VelaType.label,
    bodyLarge = VelaType.body,
    bodyMedium = VelaType.body,
    bodySmall = VelaType.caption,
    labelLarge = VelaType.label,
    labelMedium = VelaType.caption,
    labelSmall = VelaType.caption,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun VelaTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = VelaColorScheme, typography = MaterialType, shapes = VelaShapes) {
        // 不用水波纹:按下是「整颗变淡」,由 PressTarget 自己做。必须在 MaterialTheme 里面覆写——
        // MaterialTheme 自己会给一份默认的波纹
        CompositionLocalProvider(LocalRippleConfiguration provides null, content = content)
    }
}
