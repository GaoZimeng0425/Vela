package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import com.gaozimeng.vela.android.ui.theme.velaSpatialFast
import kotlin.math.max

/** 收起时的输入条多高:一粒药丸,一行触控区加上下各一档 xs(48 + 4 × 2 = 56)。参照上量到的就是 56 */
internal val ComposerCollapsedHeight: Dp = TouchTarget + DesignTokens.Spacing.xs.dp * 2

/**
 * 展开时的输入条多高:收起的高度再加一行输入框(那一行也按触控区算高)。
 * 参照上量到 102,这里 104:四周留白只能取 4dp 一档,多出来的 2dp 看不出来,不为它往刻度里加新的一档
 */
internal val ComposerExpandedHeight: Dp = ComposerCollapsedHeight + TouchTarget

/**
 * 输入条的外壳与里面三样东西的摆法:左边档位胶囊([chip]),右边几粒按钮([actions]),输入框([field])。
 *
 * 收起时三样在一行,输入框夹在中间;展开时([tall])输入框独占上面一层。两种样子之间只有一个 0 到 1 的进度在走,
 * 高度、输入框的位置与宽度都从它算;弹簧可以半路折返,从当下的位置接着走。胶囊与按钮始终贴着底,展开时原地不动。
 *
 * 窄屏、大字体时先保住右边的按钮,再保住占位字([hintWidth],px),最后才轮到胶囊:它的名字截得起。
 *
 * 底是实的(页面底色上叠一层白阶):身后滚着消息,透上来会和「说点什么…」叠在一起。
 */
@Composable
internal fun ComposerSurface(
    tall: Boolean,
    hintWidth: Int,
    chip: @Composable () -> Unit,
    actions: @Composable () -> Unit,
    field: @Composable () -> Unit,
    modifier: Modifier = Modifier,
) {
    val corner by animateDpAsState(if (tall) DesignTokens.Radius.xl.dp else ComposerCollapsedHeight / 2, velaSpatial(), label = "corner")
    val expansion = animateFloatAsState(if (tall) 1f else 0f, velaSpatial(), label = "expansion")
    val shape = RoundedCornerShape(corner)
    Box(
        modifier
            .barSurface(shape)
            .testTag("composer-surface")
            // 高度一步到位地量、连着变地画:换行、收起几行字也走同一条弹簧。贴着底长,按钮那一行不动
            .animateContentSize(velaSpatial(), alignment = Alignment.BottomStart),
    ) {
        Layout(contents = listOf(chip, actions, field)) { (chips, buttons, fields), constraints ->
            val progress = expansion.value.coerceIn(0f, 1f)
            val edge = DesignTokens.Spacing.xs.dp.roundToPx()
            val gap = DesignTokens.Spacing.sm.dp.roundToPx()
            val inset = DesignTokens.Spacing.md.dp.roundToPx()
            val row = TouchTarget.roundToPx()
            val width = constraints.maxWidth

            // 按钮先拿够自己的,胶囊用占位字剩下的
            val buttonRow = buttons.first().measure(Constraints(maxWidth = width - edge * 2, minHeight = row, maxHeight = row))
            val room = width - edge * 2 - buttonRow.width - gap
            val chipRoom = room - lerp(hintWidth, 0, progress)
            val chipBox = chips.first().measure(Constraints(maxWidth = chipRoom.coerceAtLeast(row), minHeight = row, maxHeight = row))

            val start = lerp(edge + chipBox.width + gap, inset, progress)
            val end = lerp(edge + buttonRow.width, inset, progress)
            // 展开时抬过整行按钮(连它底下那一档):几行字的时候也不压着按钮的触控区
            val lift = lerp(edge, edge + row, progress)
            val tallest = if (constraints.hasBoundedHeight) (constraints.maxHeight - edge * 2 - row).coerceAtLeast(row) else Constraints.Infinity
            val fieldBox = fields.first().measure(Constraints.fixedWidth((width - start - end).coerceAtLeast(0)).copy(maxHeight = tallest))

            val height =
                if (tall) {
                    max(ComposerExpandedHeight.roundToPx(), fieldBox.height + edge * 2 + row)
                } else {
                    max(ComposerCollapsedHeight.roundToPx(), fieldBox.height + edge * 2)
                }
            layout(width, height) {
                chipBox.place(edge, height - edge - row)
                buttonRow.place(width - edge - buttonRow.width, height - edge - row)
                fieldBox.place(start, height - lift - fieldBox.height)
            }
        }
    }
}

/** 底部那一条(输入条、断开时顶替它的那一条)离屏幕两边、离键盘各留多少;上面叠着放行卡时隔开一档 */
internal val BottomBarMargins =
    PaddingValues(
        start = DesignTokens.Spacing.lg.dp,
        end = DesignTokens.Spacing.lg.dp,
        top = DesignTokens.Spacing.sm.dp,
        bottom = DesignTokens.Spacing.lg.dp,
    )

/** 底部那一条的外壳:实底、描边、顶上受光 */
internal fun Modifier.barSurface(shape: Shape): Modifier =
    clip(shape)
        .background(VelaColors.backdrop)
        .background(VelaColors.fill)
        .border(Hairline, VelaColors.glassEdge, shape)
        .drawBehind {
            // 卡顶受光那一条(GlassCard 同一张方子)
            val inset = HighlightInset.toPx()
            drawLine(
                color = VelaColors.glassHighlight,
                start = Offset(inset, Hairline.toPx() / 2),
                end = Offset(size.width - inset, Hairline.toPx() / 2),
                strokeWidth = Hairline.toPx(),
            )
        }

/**
 * 从输入条往上长出来的小卡(命令弹窗、换挡的小卡)的开合:从 [origin] 那一角长出来、缩回去,半路能折返。
 * 外面用 [floatAbove] 摆在输入条正上方。
 */
@Composable
internal fun PopFromBar(
    visible: Boolean,
    origin: TransformOrigin,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(velaEffects()) + scaleIn(velaSpatial(), initialScale = POP_SCALE, transformOrigin = origin),
        exit = fadeOut(velaEffects()) + scaleOut(velaSpatialFast(), targetScale = POP_SCALE, transformOrigin = origin),
        modifier = modifier,
    ) { content() }
}

/** 小卡刚冒出来与快收走时多大 */
private const val POP_SCALE = 0.85f

/**
 * 摆在自己本来位置的正上方,不占高度:小卡开合时输入条、放行卡与身后的消息都不挪位。
 * 能用的高度照外面给的,放不下就在小卡里滚。
 */
internal fun Modifier.floatAbove(): Modifier =
    layout { measurable, constraints ->
        val card = measurable.measure(constraints.copy(minWidth = 0, minHeight = 0))
        layout(card.width, 0) { card.place(0, -card.height) }
    }
